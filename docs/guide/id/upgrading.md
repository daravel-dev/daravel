<!-- source: upgrading.md -->
<!-- sha256:e87a10ebeaba -->
# Upgrade ke 1.38

Halaman ini untuk aplikasi yang berjalan di Daravel 1.37.x dan akan pindah
ke 1.38. Yang disebutkan di sini adalah apa yang perlu dikerjakan sendiri, lalu apa
yang bisa mengejutkan. Setiap butir diawali dengan apa yang harus dikerjakan atau apa
yang kini berlaku, dan berlaku untuk Anda hanya bila Anda memakai apa yang disebutnya.
Daftar lengkapnya ada di bagian "Upgrading can change what an application sees" pada
[changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md); baca di
sana catatan package tambahan yang Anda pakai. 1.38 mensyaratkan Dart 3.14 atau lebih
baru, sama seperti 1.37. Aplikasi yang masih di 1.36 mengerjakan
[Upgrade ke 1.37](#upgrade-ke-137) di bawah lebih dulu; sesudah itu Anda bisa langsung
pindah ke 1.38 dalam satu langkah.

Periksa hal-hal ini lebih dulu. Compiler dan start tidak melaporkannya:

- **Mailable di queue yang menyebut `queue` atau `connection` sendiri.** Kini mail itu juga
  masuk ke sana dari `queue(...)` dan `later(...)`, dan tidak terkirim bila tidak ada worker
  yang mengambil queue itu ([di bawah](#138-yang-memberi-hasil-lain-tanpa-error)).
- **Atribut `Cast.enumeration` yang diisi kiriman client tanpa validasi.** Nilai yang tidak dikenal enum
  itu menjadi `500` ([di bawah](#138-yang-gagal-saat-berjalan)).
- **`dartisan down` di skrip deploy.** Perintah ini kini juga menahan queue worker dan
  scheduler ([di bawah](#138-yang-memberi-hasil-lain-tanpa-error)).
- **Skrip yang menjalankan server baru sebelum menghentikan yang lama**, dengan
  `APP_PROCESSES` di atas 1 atau `SERVER_SWAP=true`. Server yang baru berhenti
  ([di bawah](#138-yang-bisa-menghentikan-start)).

Di 1.38 tidak ada pengaturan baru yang harus ditambahkan. Beberapa nilai yang diterima 1.37 kini
ditolak ([di bawah](#138-yang-bisa-menghentikan-start)), dan `dart fix` tidak perlu mengubah apa pun.

## Langkah-langkahnya
<!-- sha256:923c76df6864 -->

1. Perbarui alatnya, pindahkan package-nya, lalu biarkan alatnya mencari apa yang
   bisa ditemukan:

   ```bash
   dartisan self-update     # the notes of `upgrade` are those of its own version
   dartisan upgrade         # moves every Daravel package, names what to look at
   dart fix --apply
   dart analyze
   dartisan lint
   dart test
   dartisan doctor
   ```

   Bila dikerjakan sendiri, tulis `^1.38.0` di `pubspec.yaml` untuk `daravel` dan
   semua package Daravel lainnya, semuanya sekaligus, lalu jalankan
   `dart pub upgrade`.
2. Perbaiki apa yang disebut perintah-perintah itu. `doctor` membuat setiap singleton
   aplikasi, jadi jalankan di tempat database dan Redis dari `.env` Anda bisa
   dihubungi.
3. Telusuri daftar-daftar di bawah. Pencariannya memakai `git grep`, yang bekerja sama
   di semua shell dan membaca file yang dilacak git, jadi `.env` tidak ikut dibaca. Bila
   pencarian tidak menemukan apa-apa, butir itu tidak berlaku untuk Anda, kecuali
   disebutkan lain.
4. Bila project Anda punya `AGENTS.md` buatan Daravel, jalankan
   `dartisan mcp:install` lagi: file itu menyebut versi yang dipakai project.
5. Jalankan `dartisan doctor --production` dengan pengaturan server sebelum deploy: di
   server, atau dengan salinan `.env`-nya. Dengan `APP_ENV=local` perintah ini selalu
   gagal, sebab sebagian besar pemeriksaannya dilewati. 1.38 tidak membawa migration
   sendiri.
6. Restart server pada deploy pertama 1.38, juga bila deploy Anda biasanya memakai swap
   (`serve:swap`, `SIGHUP`, `systemctl reload`):

   ```bash
   sudo systemctl daemon-reload     # when the unit file has changed
   sudo systemctl restart api api-queue api-schedule
   ```

   Swap mengganti proses-proses server, bukan supervisor-nya, padahal supervisor 1.38
   membawa perbaikan sendiri.

## Yang berubah di 1.38
<!-- sha256:e8a6e967fe0f -->

### 1.38: yang bisa menghentikan start
<!-- sha256:6cdd86aaa7d4 -->

- **Hentikan server lama sebelum menjalankan yang baru, atau pakai `serve:swap`**, dengan
  `APP_PROCESSES` di atas 1 atau `SERVER_SWAP=true`. Start di samping server lain dari aplikasi
  yang sama di mesin ini, dengan `APP_PORT` dan `storage/` yang sama, gagal setelah 2 detik dan
  menyebut pid server itu. Sebelumnya start menunggu port-nya 12 detik lalu gagal, atau server
  baru itu berjalan di sampingnya. Server yang sedang berhenti tetap ditunggu, jadi
  `systemctl restart` tidak perlu diubah.
- **Beri host name atau `APP_PORT` sendiri-sendiri pada dua container yang berbagi `storage/`**,
  bila keduanya menjalankan server seperti itu dan diberi host name yang sama. Keduanya dianggap
  satu mesin, dan yang kedua tidak mau start, kecuali bila pid server-nya sama di keduanya,
  misalnya 1.
- **Tulis angka untuk `queue:work` dengan digit saja**, di file unit, konfigurasi Supervisor, dan jadwal
  (`git grep -nE "queue:work.*--(memory|tries|timeout|sleep|max-jobs|max-time)"`): `--memory=128`,
  bukan `128M`, dan `--max-time=3600`, bukan `1h`. Dulu worker dengan nilai yang bukan angka berjalan
  tanpa batas itu, tanpa pemberitahuan; kini ia menyebutkannya dan berakhir dengan exit code 64 sebelum
  job pertamanya. `--sleep` dan `--max-time` boleh berupa pecahan detik, `--sleep=0.5`.
- **Tulis `AUTH_TOKEN_EXPIRATION` sebagai jumlah menit, atau `0` bila tanpa masa berlaku.** Nilai di bawah 0
  menghentikan start: bagi `pruneExpired()` semua token sudah kedaluwarsa. Begitu juga nilai di atas 500000000
  (sekitar 950 tahun), batas tertinggi yang diterima. Dengan `0`, yang dulu membuat semua token ditolak lalu
  dihapus, token kini berlaku sampai `expires_at`-nya sendiri, seperti di Sanctum; begitu juga
  `expiration: Duration.zero` pada guard yang dibuat di Dart.
- **Cari timeout job yang bernilai `0`** (`--timeout=0`, `Duration.zero` di `Job.timeout` atau di sebuah plan
  Horizon). Kini itu berarti tanpa batas, seperti di Laravel: job yang macet menahan worker-nya; di bawah Horizon,
  dengan driver queue buatan sendiri yang bukan `ExtendingQueueDriver`, job itu tetap berakhir bersama
  reservasinya. Dulu job dengan `0` langsung gagal dan ada di `failed_jobs`: periksa apakah handler-nya sudah
  mengerjakan tugasnya sebelum Anda menjalankan `queue:retry`.
- **Tulis timeout database dalam detik bulat** (`DB_CONNECT_TIMEOUT`, `DB_QUERY_TIMEOUT`,
  `DB_IDLE_TRANSACTION_TIMEOUT`): `30`, bukan `30s` atau `1.5`. Nilai lain menghentikan start di PostgreSQL, MySQL,
  dan MariaDB. Dulu nilai itu dilewati: yang berlaku nilai bawaannya, dan untuk transaksi yang diam tidak ada batas.
- **Tulis `JWT_DENYLIST_MAX_ENTRIES` sebagai 1 atau lebih, serta `CACHE_MAX_ENTRIES` dan
  `CACHE_PROCESS_MAX_ENTRIES` sebagai 0 atau lebih.** Angka lain menghentikan start, juga di `CacheConfig` yang
  ditulis di Dart. Dengan denylist 0 entri, token tetap berlaku sesudah logout.
- **Tulis nilai di atas 0 untuk** `REVERB_SCALING_POLL`, `REVERB_APP_RATE_LIMIT_DECAY_SECONDS`,
  `REVERB_APP_ACTIVITY_TIMEOUT`, dan `REVERB_PULSE_INGEST_INTERVAL`. Dengan 0, start kini berhenti. Dulu akibatnya
  loop tanpa jeda, rate limit yang mati, dan koneksi yang tertutup setelah dua detik.
- **Isi `balanceCooldown` sebuah plan Horizon dengan `BalanceStrategy.auto`, nilai bawaannya, dengan satu milidetik
  atau lebih, dan `HORIZON_KILL_GRACE` dengan 0 atau lebih** (`git grep -n "balanceCooldown"`). Nilai lain
  menghentikan start. Dulu akibatnya loop tanpa jeda, dan job yang dihentikan paksa sebelum timeout-nya.
- **Tulis `REDIS_MAX_IN_FLIGHT` sebagai 1 atau lebih, dan `REDIS_CONNECT_TIMEOUT` di atas 0** (`daravel_redis`).
  Nilai lain menghentikan start; 0 di sana tidak pernah berarti "tanpa batas", dan tidak ada perintah yang sampai
  ke Redis.
- **Tulis `COORDINATOR_LAG_SHED_MS` dalam milidetik bulat, 1 atau lebih**: `50`, bukan `50ms` atau `0.5`. Nilai
  lain menghentikan start. Dulu 0 tidak mematikan penolakan, melainkan menolak setiap broadcast antar-isolate
  sebuah server. Agar tidak ada yang ditolak, tulis angka yang besar.
- **Yang tidak lagi bisa dikompilasi**: filter buatan sendiri (`extends Filter`,
  `daravel_teorion`) yang punya anggota bernama `parameters`. Ganti nama milik Anda;
  `dart analyze` menyebutnya.

### 1.38: yang gagal saat berjalan
<!-- sha256:3c6bca8488d1 -->

- **Validasi nilai yang diberikan ke atribut `Cast.enumeration`** (`git grep -n "Cast.enumeration("`),
  dengan `Rules.enumValues(Status.values)`. Teks yang bukan nama di enum itu, juga teks kosong, kini
  melempar `ArgumentError`, yaitu `500` di sebuah request. Dulu teks itu disimpan, lalu dibaca sebagai
  `null`. Baris yang sudah berisi teks seperti itu tetap terbaca, sebagai `null`.
- **Tulis angka untuk `db:backup --keep` dengan digit saja** (`git grep -n "db:backup"`, dan crontab):
  `--keep=14`. Dengan `--keep=14d` backup tetap dibuat seperti dulu dan tidak ada backup lama yang
  dihapus, tetapi kini perintahnya menyebutkan itu dan berakhir dengan exit code 64, jadi yang
  terjadwal tercatat gagal. Dulu ia berakhir dengan 0, dan backup-nya menumpuk.
- **Tulis `--snapshot-hours` dan `--interval` dari `db:replicate` di atas 0.** Dengan 0 perintah itu kini berakhir
  dengan exit code 64 dan tidak mereplikasi apa pun. Periksa perintah start service-nya sebelum upgrade. Dulu
  `--snapshot-hours=0` membuat satu generasi pada setiap sync dan menghapus generasi yang lama.
- **Tulis jumlah hari `activitylog:clean` sebagai 0 atau lebih** (`daravel_activitylog`): `--days`, dan
  `ACTIVITY_LOGGER_DELETE_RECORDS_OLDER_THAN_DAYS`. Nilai di bawah 0 tidak menghapus apa pun dan berakhir
  dengan 1. Dulu seluruh log terhapus.
- **Di PostgreSQL, hapus dulu apa yang membutuhkan sebuah tabel**
  (`git grep -nE "\.(drop|dropIfExists)\("`). `Schema.drop` dan `dropIfExists` tidak lagi menambahkan
  `CASCADE`, yang di Laravel memang tidak pernah ada: selama ada view atau foreign key tabel lain yang
  membutuhkan tabel itu, hasilnya `QueryException`, dan migration yang rollback-nya terhenti di situ
  tidak mengubah apa pun, kecuali bila memakai `withinTransaction => false`. Migration yang sudah
  ditarik sebelumnya oleh `migrate:rollback` yang sama tetap tertarik. Dulu view dan foreign key itu ikut terhapus
  tanpa pemberitahuan, juga milik aplikasi Laravel di database yang sama. Periksa urutan di `down()`
  migration Anda.
- **Periksa `whereRaw` yang teksnya dirangkai** (`git grep -n "whereRaw("`), sebelum `update()` atau
  `delete()`. Dengan `whereRaw('')` sebagai satu-satunya kondisi, keduanya kini melempar
  `UnsupportedError`; dulu semua baris ikut ditulis. Bila memang semua baris yang dimaksud, hilangkan
  `whereRaw` itu.
- **Kirim salah satu ujung dari rentang yang wajib** (`git grep -nE "Filter\.(range|dateRange)\("`,
  `daravel_teorion`): `?views_min=1`, bukan `?views=1`. Dulu namanya saja sudah cukup untuk
  `.required()`, padahal tidak menyaring apa pun; kini itu `400`. `validationRules` sebuah form
  request juga memeriksa kedua ujungnya, bukan lagi namanya.
- **Tangkap `ConnectionException` di tempat panggilan `Http` hanya melihat status.** Jawaban gzip
  yang terputus di tengah kini melempar exception itu, juga dengan `sink` dan `sinkToFile`, yang
  lalu tidak meninggalkan file. Sebelumnya itu respons sukses dengan body separuh
  ([HTTP client](http-client.md)).
- **Tulis `nullable` bila field dengan `in:null` boleh null**
  (`git grep -nE "in:([^'|]*,)?null\b"`). Dulu null di sana dianggap teks `null` dan diloloskan; kini itu
  `422`, seperti di Laravel. Dengan `not_in:null` sebaliknya: null kini diterima.
- **Beri user ACL Redis perintah `HGET`, dan `ZRANGEBYSCORE` pada engine `list`**, bila user itu hanya boleh
  memakai perintah satu per satu dan menjalankan `queue:clear` atau `horizon:clear` (`daravel_redis`). Tanpa
  keduanya command itu gagal dan tidak menghapus apa pun. Bila unique lock juga ada di Redis, `GET` pun
  diperlukan.
- **`daravel_permission`: role atau permission untuk model yang sudah Anda hapus** menjadi
  `ModelNotFoundException`, yaitu `404` di sebuah request. Sebelumnya baris yang tidak terlihat
  siapa pun ikut ditulis ([Permissions](permissions.md#model)).
- **`dartisan mcp:app --user=<id>` berhenti bila tidak ada user dengan id itu** (`daravel_mcp`).
  Sebelumnya setiap pesan dilayani sebagai tamu. Periksa pengaturan client desktop yang
  menjalankannya.

### 1.38: yang memberi hasil lain, tanpa error
<!-- sha256:96f76de728cb -->

- **Cari pengaturan tanpa nilai**, atau yang bernilai `null`
  (`grep -niE "^[^#=]*=\s*[\"']?\s*(\(?null\)?)?\s*[\"']?(\s+#.*|\s*)$" .env`).
  `APP_ENV=` kini berarti `production`: dengan `APP_DEBUG=true` start berhenti, dan `migrate:fresh` menolak berjalan.
  Direktori, tabel, host, disk, guard, atau queue yang kosong berarti nilai bawaannya. Pindahkan yang ditinggalkan
  `FILESYSTEM_LOCAL_ROOT`, `FILESYSTEM_PUBLIC_ROOT`, `SESSION_FILES`, atau `LOG_PATH` yang kosong di direktori
  aplikasi, atau tulis `.` agar tetap di sana. Dengan `DB_DATABASE` kosong, PostgreSQL memakai database yang bernama
  sama dengan user-nya: tulis nama database-nya.
  - `DB_SEARCH_PATH=` di samping `DB_SCHEMA` berarti schema itu. Dulu berarti `public`: hapus `DB_SCHEMA` bila
    itu yang dimaksud.
  - `QUEUE_DEFAULT=null` dulu berarti queue bernama `null`. Job yang menunggu di sana perlu dikerjakan sekali oleh
    worker dengan `--queue=null`.
  - `REVERB_APP_SECRET=null` dan `PUSHER_APP_SECRET=null` berarti tidak ada secret. Dulu teks `null` itulah
    secret-nya: tulis secret yang sebenarnya, juga di sisi pemakai API-nya.
  - `HORIZON_PATH`, `PULSE_PATH`, `LOG_VIEWER_PATH`, atau `API_DOCS_PATH` yang kosong berarti path bawaannya. Dulu
    berarti `/`, menggantikan halaman aplikasi sendiri: tulis `/` bila itu yang dimaksud.
- **Periksa nilai bertanda kutip di environment proses**, misalnya dari `docker run --env-file`. Tanda kutipnya tidak
  lagi menjadi bagian dari nilai, seperti di Laravel. Dulu `APP_ENV="production"` di sana bukan `production`.
- **Pastikan ada worker yang mengambil queue yang disebut sebuah mailable**
  (`git grep -nw "ShouldQueue"`): `queue:work --queue=default,mail` untuk
  mailable dengan `String? get queue => 'mail'`, dan `queue:work redis --queue=mail` bila `connection`-nya
  juga `'redis'`. `Mail.to(...).queue(mail)` dan `.later(...)` kini
  mengikuti `queue` dan `connection`-nya, dan `queue` juga `delay`-nya, seperti yang sudah berlaku
  untuk `send`; sebelumnya mail langsung masuk ke queue default. Yang disebut di panggilannya
  sendiri didahulukan, masing-masing untuk dirinya: dengan `queue: 'default'` saja, `connection` dan
  `delay` milik mailable tetap berlaku.
- **Periksa apa yang berjalan selama aplikasi down**
  (`git grep -nE "dartisan(\.dart)? +(down|up)\b|command\('(down|up)\b"`). Setelah `dartisan down`,
  queue worker menyelesaikan job-nya dan tidak mengambil yang baru, dan task terjadwal yang jatuh
  tempo dilewati tanpa diganti, seperti di Laravel. Jadi di skrip deploy,
  `queue:work --stop-when-empty` sesudah `down` selesai tanpa mengerjakan job: jalankan sebelumnya,
  atau dengan `--force`. Untuk yang harus tetap berjalan, tersedia:
  - `queue:work --force`, dan `force: true` di `SupervisorPlan` Horizon. Worker yang tertanam tidak
    punya pengaturan itu: jalankan `queue:work --force` di samping server;
  - `evenInMaintenanceMode()` pada sebuah task, misalnya backup. Task yang mengakhiri maintenance itu
    sendiri, `schedule.command('up')`, membutuhkannya; tanpa itu aplikasi tetap down.

  `down` tidak menunggu job yang sedang berjalan. Apa yang tidak boleh bertemu job tetap menuntut
  worker dihentikan ([Mode maintenance](deployment.md#mode-maintenance)).
- **Periksa `HTTP_MAX_QUEUE_DELAY` bila Anda mengaturnya sendiri, dan alert pada peringatannya**
  (`git grep -nE "HTTP_MAX_QUEUE_DELAY|event loop .*behind"`). Tidak ada yang ditolak dalam
  burst yang selesai dalam tiga kali batas itu, 1,5 detik dengan nilai default. Agar penolakan
  datang secepat dulu, isi sepertiga dari lama burst yang Anda terima. Dalam badai, jumlah `503`
  lebih banyak dari dulu, di tempat client sebelumnya terkena timeout-nya sendiri. Bunyi
  peringatannya kini `a request has waited 612ms for the event loop` atau
  `one more request would wait 512ms for the event loop, behind 480 others`; dulu
  `event loop 612ms behind` ([Burst dan badai](deployment.md#burst-dan-badai)).
- **Periksa apa yang membaca exit code server.** `bin/server` yang tidak bisa start, misalnya karena
  port-nya terpakai, kini menulis `Error: ...` dan berakhir dengan 1. Dulu itu stack trace
  dan 255. `bin/server.dart` yang menangkap sendiri error seperti itu hanya mendapatnya dari
  `serveWith(createApp)`, tanpa `arguments:`.
- **`queue:work --stop-when-empty` selesai sesudah job yang database-nya, atau store lainnya, tidak
  terjangkau**, dan menyisakan job lain untuk run berikutnya, seperti di Laravel. Dulu semua job
  diambil, dan semuanya gagal.
- **Ganti nama pesan buatan sendiri untuk ukuran sebuah `array` atau `list`**
  (`git grep -nE "(min|max|between|size|gte?|lte?)\.string"`): `max.array`, yang dulu `max.string`. Pesan
  untuk teks itu dulu dipakai bila client mengirim teks di sana.
- **Kirim alias sebuah rentang, atau hapus `.alias()`-nya**
  (`git grep -nE "Filter\.(range|dateRange)\("`, `daravel_teorion`). `Filter.range().alias('v')` kini
  membaca `v_min` dan `v_max`, bukan lagi `views_min` dan `views_max`: client yang mengirim nama lama
  mendapat daftar tanpa filter itu. `.withDefault(...)` kedua filter itu dulu juga tidak berpengaruh,
  dan kini berlaku ([Filter](query-filters.md#filter)).
- **Periksa keluaran `migrate:rollback` dan `migrate:reset` di skrip**
  (`git grep -nE "migrate:(rollback|reset)"`). Dua hal kini disebut di stderr, di tempat command itu
  dulu berhenti atau menghapus tabel:
  - Migration yang tercatat tetapi tidak ada di `withMigrations()`, misalnya milik Laravel, dilewati.
  - `personal_access_tokens`, `features`, `cache`, `cache_locks`, `jobs`, `job_batches`, dan `failed_jobs`
    tetap ada selama berisi baris, atau selama migration Laravel yang membuatnya tercatat; begitu pula
    `notifications`, `sessions`, `activity_log`, dan `media`. Tabel kosong yang tertinggal bisa
    menghalangi migration Laravel berikutnya yang membuatnya: hapus dulu tabel itu
    ([Database](database.md#migrasi)). Setelah `migrate:reset` yang juga menghapus `users`, kosongkan
    token, session, dan fitur: isinya berlaku untuk siapa pun yang kemudian mendapat id penggunanya.
- **Baca stderr dari `dartisan migrate` bila berdampingan dengan Laravel.** Di situ kini disebut kolom
  yang tidak ada di tabel buatan Laravel, misalnya `expires_at` di token Sanctum 2, beserta perintah yang
  menambahkannya ([Koeksistensi Laravel](laravel-coexistence.md#apa-yang-dibagi-dan-bagaimana)).
  Exit code-nya tetap 0.
- **Pasang fake di setiap test, atau di `setUp`, untuk apa yang tidak boleh terkirim**
  (`git grep -nE "(Http|Mail|Notifications|Broadcast|Storage)\.(fake|preventStrayRequests)\(" -- test`).
  `refreshDatabase` kini melepas fake ini sesudah test yang memasangnya; dulu fake itu bertahan sampai
  akhir file. Fake dari `setUpAll` ada untuk setiap test.
- **Yang ditunda sebuah request sudah berjalan saat panggilan `TestClient` selesai**
  (`git grep -nE "takeDeferred|\.defer\(|terminate\("`), seperti di server. Test yang mengambilnya dari
  `request.takeDeferred()` tidak menemukan apa-apa lagi, dan test yang tidak memasang fake untuk
  kebutuhannya melihatnya berjalan. Dengan `DARAVEL_TEST_TRANSPORT=socket`, test yang handler-nya
  meninggalkan future yang gagal tanpa ditunggu siapa pun kini merah, seperti yang sudah berlaku di dalam
  proses.
- **Job yang memanggil `ctx.release(delay)` lalu melempar exception menunggu selama `delay` itu**
  (`git grep -n "ctx.release("`), seperti di Laravel. Dulu yang dipakai `backoff`-nya, jadi tanpa
  `backoff` job itu langsung berjalan lagi.
- **JSON:API: cari objek yang dipakai bersama dari relasi many-to-many satu kali saja di `included`**
  (`git grep -n "JsonApiRelationship"`), juga di client; dulu objek itu ada sekali untuk tiap induk.
  `relationships` setiap induk tetap menyebutnya. Relasi yang dimuat hanya karena `?include=` juga
  tidak lagi muncul di antara atribut resource yang `toArray`-nya `resource.toJson()`.
- **Periksa `HttpOverrides` yang mengisi `autoUncompress = false`** (`git grep -n "autoUncompress"`). Body
  jawaban gzip untuk `Http` kini sampai dalam keadaan sudah diurai. Untuk mendapat byte seperti yang dikirim,
  daftarkan `HttpClientFactory(clientFactory: () => HttpClient()..autoUncompress = false)`.
- **Lepaskan lock yang waktunya `Duration.zero`** (`git grep -nE "Duration\.zero|0\.(seconds|minutes)"`), di
  `Cache.lock(ttl:)`, `WithoutOverlapping(expiresAfter:)`, dan `withoutOverlapping(expiresAfter:)` sebuah task.
  Seperti di Laravel, lock itu kini dipegang sampai dilepaskan, atau 365 hari bila tidak ada yang melepaskannya,
  misalnya sesudah crash. Dulu lock itu tidak menahan siapa pun. Dua yang terakhir melepaskannya sendiri.
- **Panggil `await store.pruneExpired()` sebelum membaca `MemoryStore.size`**
  (`git grep -nE "MemoryStore|pruneExpired"`). Store `memory` yang penuh kini membuang entri kedaluwarsa
  sedikit demi sedikit, jadi `size` bisa ikut menghitung entri yang sudah tidak berlaku, dan
  `pruneExpired()` menyebut angka yang lebih besar.
- **`daravel_permission` berdampingan dengan Laravel: jalankan `php artisan permission:cache-reset`
  sekali**, setelah server 1.37 yang terakhir berhenti. Laravel mendengar perubahan yang dibuat 1.38;
  yang diubah server lama bisa tidak diketahuinya sampai 24 jam.
- **`MAIL_SCHEME` selain `smtp` dan `smtps` mendapat peringatan** saat boot dan dari `dartisan doctor`.
  Nilai itu tetap dianggap `smtp`: `MAIL_SCHEME=tls` tidak mewajibkan TLS
  ([Mail](mail.md#konfigurasi)).

### 1.38: nama baru
<!-- sha256:2509a88f5658 -->

- **`ClearedLocksQueueDriver` dan `ForeignJobException`** adalah nama baru di `package:daravel`. Ganti nama
  milik Anda, atau sembunyikan nama dari package itu di import, bila `dart analyze` melaporkan bentrokan.
  `QueueManager.retryFailed` melempar yang kedua untuk job gagal milik Laravel yang koneksinya bukan
  tabel `jobs` di sini.
- **`isDownForMaintenance`** adalah parameter baru `QueueManager`, `Scheduler`, dan `HorizonMaster`. Berikan pada yang Anda
  buat sendiri; tanpa itu `dartisan down` tidak menahannya.

## Kembali ke 1.37
<!-- sha256:90a043bf9887 -->

Kode Anda kembali bersama package-nya: `evenInMaintenanceMode()`, `force:` di `SupervisorPlan`,
`keysFromEnv:`, dan nama-nama baru itu tidak bisa dikompilasi dengan 1.37.

- **Di server**, arahkan `current` ke rilis sebelumnya lalu restart server, worker, dan scheduler
  ([Deployment](deployment.md#vps-dengan-systemd-dan-caddy)), bukan dengan swap: supervisor-nya
  akan tetap yang dari 1.38.
- **Di project**, kembalikan revisi dari sebelum upgrade, beserta `pubspec.yaml` dan
  `pubspec.lock`-nya, lalu jalankan `dart pub get --enforce-lockfile`. Bundle yang dibuat dengan
  1.38 tidak boleh di-deploy lagi: build ulang.
- **Di skrip dan file unit**, hapus `--force` dari `queue:work`, karena 1.37 tidak mengenalnya.
  `dartisan down` kembali hanya menghentikan request: hentikan worker dan scheduler sendiri.
- **Bila berdampingan dengan Laravel, jangan jalankan `migrate:rollback`.** 1.38 mungkin sudah mencatat
  `CreateCacheTable`, `CreateJobsTable`, `CreateFeaturesTable`, atau `CreatePersonalAccessTokensTable`
  untuk tabel yang dibuat Laravel, dan 1.37 menghapus tabel itu beserta semua barisnya. `migrate`-nya juga
  berhenti di tabel yang ditinggalkan rollback dari 1.38.

1.38 tidak membawa migration sendiri, jadi tidak ada yang perlu di-rollback, dan tidak ada pengaturan
baru untuk `.env`. Server dan worker dari kedua versi bisa berjalan berdampingan di satu database dan satu
Redis selama Anda berpindah, dan juga selama Anda kembali; selama itu `dartisan down` hanya menahan worker
dari 1.38.

## Upgrade ke 1.37
<!-- sha256:7cf607043360 -->

Bagian ini untuk aplikasi yang berjalan di Daravel 1.36.x, baik yang berhenti di 1.37
maupun yang lanjut ke versi sesudahnya. Setiap butir diawali dengan apa yang harus
dikerjakan atau apa yang kini berlaku, dan berlaku untuk Anda hanya bila Anda memakai
apa yang disebutnya. 1.37 mensyaratkan Dart 3.14 atau lebih baru, sama seperti 1.36.
Aplikasi yang masih di 1.36.0 membaca juga catatan 1.36.1 di
[changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md), dan yang
masih di 1.35 mengerjakan [Upgrade ke 1.36](#upgrade-ke-136) di bawah lebih dulu.

Langkah-langkahnya sama dengan [yang di atas](#langkah-langkahnya). Untuk berhenti di
1.37, tulis sendiri `">=1.37.0 <1.38.0"` untuk semua package Daravel, lalu jalankan
`dart pub upgrade`: `^1.37.0` juga mengambil versi sesudahnya. 1.37 tidak membawa
migration sendiri, dan tidak ada pengaturan yang harus diubah.

Restart server pada deploy pertama, jangan memakai swap: supervisor 1.37 membawa
perbaikan sendiri. Dengan `CACHE_STORE=file`, hentikan semua proses 1.36 sebelum proses
versi baru dimulai: keduanya tidak saling menunggu lock, jadi selama dua-duanya
berjalan, satu lock bisa diambil dua proses, atau dua hit terhitung satu.

Periksa hal-hal ini lebih dulu. Compiler dan start tidak melaporkannya:

- **`dartisan migrate:rollback --step=N` di dalam skrip.** Yang dibatalkan kini N
  migration, seperti di Laravel, bukan lagi N batch
  ([di bawah](#137-yang-memberi-hasil-lain-tanpa-error)).
- **`truncate()` di PostgreSQL.** Kini ditolak untuk tabel yang dirujuk foreign key;
  sebelumnya tabel-tabel yang merujuknya ikut dikosongkan
  ([di bawah](#137-yang-gagal-saat-berjalan)).
- **Route dengan `throttle` dan `auth` atau `can`, dan beberapa route yang bisa menjawab
  path yang sama.** Middleware berjalan dalam urutan Laravel, dan route lain bisa jadi
  yang menjawab ([di bawah](#137-yang-memberi-hasil-lain-tanpa-error)).
- **Pembayaran Stripe dalam UGX, BHD, JOD, KWD, OMR, atau TND.** Yang ditagihkan terlalu
  sedikit ([di bawah](#137-yang-memberi-hasil-lain-tanpa-error)).

### 1.37: yang bisa menghentikan start
<!-- sha256:705b562123b6 -->

- **Beri nama lain pada command buatan sendiri yang bernama `profile`**
  (`git grep -n "'profile'" -- bootstrap lib`). `dartisan` kini punya command itu, dan
  dengan dua command bernama sama tidak ada satu pun command `dartisan` yang berjalan
  (`Duplicate command "profile"`).
- **Beri nama sendiri-sendiri pada dua migration yang `name`-nya sama**: untuk yang belum
  pernah dijalankan, nama file-nya. `migrate`, `migrate:rollback`, `migrate:reset`, dan
  `migrate:fresh` berhenti sebelum melakukan apa pun; sebelumnya yang kedua tidak pernah
  dijalankan.
- **Jangan tulis key yang sama dua kali di migration lama**: `table.unique(['email'])`
  sesudah `.unique().change()`, atau `ADD PRIMARY KEY` sesudah `table.primary([...])`. Kini
  yang pertama juga membuat key-nya, jadi yang kedua gagal di database baru (CI,
  `migrate:fresh`). Hapus salah satunya.
- **Pakai queue `database` atau `redis` bersama scheduler yang tertanam.**
  `--embed-scheduler` (`SERVER_EMBED_SCHEDULER=true`) tidak mau start dengan
  `QUEUE_CONNECTION=memory` atau `QUEUE_UNIQUE_LOCK_STORE=memory`: di sana job dari
  jadwal hilang.
- **Berikan queued listener satu kali saja.** Listener yang sama di dua panggilan
  `withEvents` menghentikan start (`Queued listener [...] is registered twice.`);
  sebelumnya hanya panggilan terakhir yang berlaku.
- **Letakkan apa yang mendahului route binding sebelum `can` di `m.priority([...])`**
  (`git grep -n "priority(\["`). Bila terbalik, policy menerima id, bukan model, dan
  menjawab `403` kepada semua orang; kini start menyebutkan route-nya.
- **Tulis angka dari 0 sampai 1 di `UPSTREAM_SHADOW_SAMPLE`** (`0.01`). `1%` dan `0,01`
  sebelumnya dianggap tidak diisi.
- **Dengan `APP_PROCESSES` atau `SERVER_SWAP`, tunggu sampai server melayani sebelum deploy
  melakukan swap.** `SIGHUP` atau `serve:swap` yang datang lebih awal ditolak, dan server
  yang port-nya dipakai program lain tidak mau start.
- **`CreatePermissionTables` dari `daravel_permission` melempar error** bila `permissions`
  ada tetapi tabel lainnya ada yang tidak, atau, di MySQL dan MariaDB, foreign key-nya ada
  yang tidak. Pesannya menyebutkan apa yang kurang.
- **Yang tidak bisa dikompilasi lagi**: `switch` atas `SchemaDifferenceKind` tanpa case untuk
  `missingKey` dan `extraKey`, dan model yang meng-override `loadMissing` dengan
  `List<String>` (kini `List<Object>`). `dart analyze` menyebutkan keduanya.

### 1.37: yang gagal saat berjalan
<!-- sha256:98436ca9f59c -->

- **Tulis `truncate(cascade: true)` bila tabel-tabel yang merujuk ke tabel ini juga
  dimaksud** (`git grep -n "truncate("`). Di PostgreSQL `truncate()` tidak lagi menambahkan
  `CASCADE`, yang di Laravel ditambahkan: tabel yang dirujuk foreign key menghasilkan
  `QueryException`, dan tidak ada yang dikosongkan. Periksa dulu apa yang selama ini
  dikosongkan panggilan seperti itu.
- **Pilih kolom pengurut dari sebuah join, dan beri alias pada kolom lain yang namanya
  sama**: `select(['posts.id', 'authors.id as author_id'])`. `cursorPaginate()` atas join
  menghasilkan `CursorOrderError`, dan `chunkById()` menghasilkan `StateError`, bila
  baris-barisnya memuat kolom tabel lain dengan nama itu; sebelumnya keduanya melanjutkan
  dari nilai yang salah.
- **Periksa `DB.transaction(timeout:)` di sekeliling pekerjaan yang lama.** Body yang selesai
  sesudah waktunya di-rollback, juga bila ia membuat isolate sibuk; sebelumnya di-commit.
- **Keluarkan SQL yang mengakhiri transaksi dari test yang memakai `refreshDatabase`**
  (`COMMIT`; di MySQL dan MariaDB juga `CREATE`, `ALTER`, `DROP`, atau `TRUNCATE`). Test itu
  kini gagal; sebelumnya baris-barisnya tertinggal untuk test berikutnya.
- **Await `validate()` sebelum `validated()`** (`git grep -n "validated()"`). Sesudah validasi
  yang gagal, `validated()` melempar `ValidationException`, dan sebelum validasinya selesai
  `StateError`; sebelumnya ia memberikan input apa adanya. `request.validate` dan form
  request tetap seperti semula.
- **`restore()`, dan penulisan sesudah `onlyTrashed()`, pada model tanpa `softDeletes`**
  menghasilkan `StateError`. Sebelumnya semua baris yang cocok dengan query ikut ditulis.
- **`save()` dengan primary key yang diganti, padahal barisnya sudah tidak ada**, melempar
  `ModelNotFoundException`; sebelumnya mengembalikan `true`.
- **`catch` di sekeliling query yang menunggu `QueryException` dari listener `DB.listen`
  Anda sendiri** tidak lagi menerimanya: apa yang dilempar listener keluar apa adanya.
- **Berikan `timeout` yang cukup pada panggilan ke service coordinator buatan sendiri.** Dengan
  satu isolate, panggilan itu kini juga berakhir sesudah satu detik, sama seperti dengan
  beberapa isolate; sebelumnya ia menunggu.
- **Berikan semua penerima dan lampiran lewat constructor `MailMessage`.** Daftar-daftarnya
  tidak bisa diubah lagi.
- **Test dengan `Http.fake`**: stub yang lebih panjang dari `maxResponseSize()`, atau yang
  stream-nya tidak selesai dalam `timeout()`, gagal seperti jawaban sungguhan.
  `expectNoImports()` gagal untuk direktori yang tidak ada.
- **Bulatkan harga sebelum sampai ke `Payment.checkout`** (`daravel_payments`), dan beri ongkos
  kirim baris sendiri. Jumlah dengan desimal lebih banyak daripada yang dimiliki mata
  uangnya, dan di Stripe `items` yang totalnya tidak sama dengan `amount`, menghasilkan
  `ArgumentError` ([Payments](payments.md)).
- **Tulis `{+name}` di template URI resource MCP yang nilainya memuat `/`.** `{name}` tidak lagi
  cocok dengan nilai yang memuat `/` atau `\`, juga tidak sebagai `%2F` atau `%5C`
  ([MCP](mcp.md)).
- **Sediakan tabel `cache_locks`** (`CreateCacheTable`, atau migration milik Laravel) dengan
  `MCP_SESSION_STORE=database`, dan untuk `daravel_livekit` dengan `CACHE_STORE=database`:
  keduanya kini mengambil lock.
- **Jalankan semua proses yang memakai folder cache `file` sebagai satu user.** Lock atau entri
  yang tidak boleh dibaca atau dihapus proses itu menghasilkan `FileSystemException`;
  sebelumnya dianggap sudah beres.

### 1.37: yang memberi hasil lain, tanpa error
<!-- sha256:42538fe3f767 -->

- **Ubah skrip yang memakai `migrate:rollback --step=N`** (`git grep -n "rollback.*--step"`, dan
  di CI Anda). `N` menghitung migration, seperti di Laravel. Tanpa `--step` tetap batch
  terakhir; jalankan sekali untuk setiap batch yang Anda maksud.
- **Periksa urutan `throttle`, `auth`, dan `can`** (`dartisan route:list` menunjukkan urutan yang
  berjalan). Ketiganya berjalan dalam urutan `$middlewarePriority` Laravel, bagaimanapun
  route menuliskannya. Tamu menerima `401` sebelum `throttle` menghitung, jadi limit yang
  harus menghitung tamu memerlukan route tanpa `auth`; dan apa yang ditolak policy ikut
  terhitung dalam limit. Middleware buatan sendiri yang ditulis di antara `throttle` dan
  `auth` kini berjalan sesudah `auth`: tulis ia sebelum keduanya bila ia menyiapkan
  sesuatu untuk mencari user (tenant, misalnya). `m.priority([...])` mempertahankan urutan
  Anda sendiri; yang disebut di situ berjalan sebelum semua yang lain, jadi awali dengan
  `EncryptCookiesMiddleware` dan `StartSessionMiddleware` bila route-nya memakai session
  ([Routing](routing.md)).
- **Jalankan `dartisan route:explain GET /items/42` bila dua route bisa menjawab satu path.**
  Nama parameter tidak lagi menentukan: teks tetap didahulukan dari parameter, lalu route
  yang didaftarkan lebih dulu, dan di antara beberapa route dengan `where('page', '.+')`
  yang masih punya bagian lebih banyak di belakangnya.
- **Dari sebelum 1.36.2: beri setiap limit dari satu limiter key sendiri dengan `by`** bila Anda menghapusnya dengan
  `RateLimiter.clear`, atau bila salah satunya hanya kadang-kadang dikembalikan. Limit
  dengan key yang sama dihitung terpisah, seperti di Laravel; hitungan yang sedang berjalan
  mulai lagi dari awal.
- **Hapus `withEvents`, `withSchedule`, `withRateLimits`, atau `withJobs` yang kedua** bila
  maksudnya mengganti yang pertama
  (`git grep -nE "\.with(Events|Schedule|RateLimits|Jobs)\("`). Kini semuanya berlaku, jadi
  listener yang diberikan dua kali berjalan dua kali.
- **Tulis lagi `.unique().change()`, `.index().change()`, dan `table.primary([...])` dari
  migration lama di migration baru**
  (`git grep -nE "(unique|index|primary)\(\)\.change\(|\.primary\(\["`). Di sebagian besar
  database ketiganya tidak membuat key, tanpa pemberitahuan, dan migration yang sudah
  berjalan tidak dijalankan lagi. `dartisan schema:diff` menyebutkan key yang tidak ada di
  database. Di database baru, migration lama kini membuatnya, jadi untuk primary key
  periksa dulu apakah sudah ada ([Database](database.md)).
- **Perbaiki baris yang ditulis `Cast.dateTimeIn(zone)` dengan offset di `dateFormat`** (`P`,
  `O`, `T`, `e`, `U`, `c`), satu kali, sebelum baris baru ditulis: nilainya meleset sebesar
  offset zona itu (`git grep -n "dateTimeIn("`). Hentikan dulu semua proses 1.36, karena
  proses itu terus menulisnya begitu, dan tidak ada yang membedakan baris yang sudah
  diperbaiki dari yang belum. Caranya ada di changelog.
- **Cari baris tanpa induk yang dibuat lewat query sebuah relasi**
  (`git grep -n "relatedQuery"`): `create`, `firstOrCreate`, dan yang lain membiarkan foreign
  key-nya `NULL`. Kini mereka mengisinya, mengalahkan apa yang disebut attributes.
- **`chunk()`, `chunkById()`, dan `lazy()` mematuhi `limit()` dan `offset()` dari query-nya.** Limit
  yang dulu tidak berpengaruh kini menghentikan penelusuran di situ. Dan
  `whereAny([], ...)` tidak cocok dengan baris mana pun; sebelumnya diabaikan.
- **Beri `Http` sebuah `when:` bila satu `POST` boleh dikirim dua kali** (`git grep -n "retry("`).
  Tanpa itu `POST` atau `PATCH` tidak dikirim lagi bila koneksinya gagal sesudah status dan semua
  header jawabannya datang.
  `asForm()` mengirim `1` dan `0` untuk boolean, dan tidak mengirim apa pun untuk `null`.
- **Job di queue `sync` dengan `retryUntil` gagal pada exception pertamanya**, dengan catatan di
  `failed_jobs`; sebelumnya job itu hilang.
- **Hapus token kedaluwarsa lewat guard yang masa berlakunya paling lama**
  (`git grep -n "pruneExpired"`) bila dua guard memakai user dan tabel yang sama.
  `pruneExpired()` juga menghapus apa yang melewati masa berlaku guard-nya
  (`AUTH_TOKEN_EXPIRATION`), jadi pemanggilan pertama bisa menghapus banyak baris, termasuk
  yang dibuat Laravel.
- **Naikkan `HTTP_SEND_TIMEOUT` bila client Anda berhenti membaca lebih dari lima menit** (unduhan
  yang dijeda, pemutar media), atau isi dengan `0`. Di Linux server memutus koneksinya;
  sebelumnya ia menunggu selamanya.
- **Isi `DB_TERMINATE_ORPHANED_SESSIONS=false` di belakang pooler** (ProxySQL, MaxScale, PgBouncer
  dalam mode transaction), juga untuk server dengan satu isolate dan worker yang tertanam.
- **MySQL dan MariaDB: atur zona waktu dengan `DB_TIMEZONE`**, bukan dengan `SET time_zone` di luar
  `DB.transaction`: yang itu tidak berpengaruh pada query berikutnya.
- **Tanyakan di assertion `Mail.fake()` siapa yang menerima mail**:
  `assertSent<WelcomeMail>((m) => m.hasTo('ana@example.com'))`. Penerima dari `Mail.to(...)`
  tidak lagi ditambahkan ke mailable-nya sendiri.
- **Task dengan `onOneServer()` memegang lock-nya selama 23 jam**; sebelumnya satu jam, seperti di
  Laravel. Task yang berjalan setiap menit punya sampai 1.380 lock di penyimpanan lock.
- **Drop sendiri tabel `notifications`, `sessions`, `activity_log`, atau `media` yang berisi baris**
  bila rollback memang harus menghilangkannya: `migrate:rollback` membiarkannya, dan
  mencetak perintah SQL-nya.
- **`App.locale`, bukan `request.attributes['locale']`**, memuat locale dari
  `SetLocaleMiddleware` (`git grep -n "attributes\['locale'\]"`).
- **Dari sebelum 1.36.2, `daravel_payments`: cari pembayaran dalam UGX, BHD, JOD, KWD, OMR, dan TND.** Stripe menarik
  seperseratus atau sepersepuluh dari jumlahnya, dan pesanannya ditandai lunas. Checkout
  dalam mata uang ini yang dimulai sebelum upgrade dan dibayar sesudahnya menjadi
  `amountMismatch`.
- **`daravel_session`: pertahankan nama cookie dengan `SESSION_COOKIE`** bila `APP_NAME` memuat
  huruf beraksen atau tanda seperti `'` atau `.`; tanpa itu pengunjung login sekali lagi.
  Telusuri juga pola di `csrfExcept`: `*` di tengah kini berlaku.
- **`dartisan schema:diff` bisa keluar dengan 1 untuk database yang dulu lolos**: kini ia juga
  membandingkan key, index, foreign key, dan check.

### 1.37: nama baru
<!-- sha256:59d73cfb2c66 -->

- **`listDirectory`, `SafeDirectories`, `PhpEnum`, `PrioritizedMiddleware`, `MiddlewarePriority`, dan
  `RunsAfterBindings`** adalah nama baru di `package:daravel`, `diagnosisLine` di
  `database_driver.dart`-nya, dan `ProfileCommand` di `package:dartisan_cli`. Ganti nama milik
  Anda, atau sembunyikan nama dari package itu di import, bila `dart analyze` melaporkan
  bentrokan.

### Kembali ke 1.36
<!-- sha256:40bb0d8b2069 -->

Kode Anda kembali bersama package-nya: `truncate(cascade: true)`, `listDirectory`, dan nama baru
lainnya tidak bisa dikompilasi dengan 1.36.

- **Di server**, arahkan `current` ke rilis sebelumnya lalu restart server, worker, dan scheduler
  ([Deployment](deployment.md#vps-dengan-systemd-dan-caddy)), bukan dengan swap: supervisor-nya
  akan tetap yang dari 1.37. Dengan `CACHE_STORE=file`, hentikan dulu semua proses.
- **Di `.env`** tidak ada yang harus dihapus: 1.36 mengabaikan `HTTP_SEND_TIMEOUT` dan
  `PULSE_WORK_QUERY_THRESHOLD`.
- **Di project**, kembalikan revisi dari sebelum upgrade, beserta `pubspec.yaml` dan
  `pubspec.lock`-nya, lalu jalankan `dart pub get --enforce-lockfile`. Bundle yang dibuat dengan
  1.37 tidak boleh di-deploy lagi: build ulang.
- **Di skrip**, `migrate:rollback --step=N` kembali menghitung batch.

1.37 tidak membawa migration sendiri, jadi tidak ada yang perlu di-rollback. Server dan worker dari
kedua versi bisa berjalan berdampingan di satu database dan satu Redis selama Anda berpindah, dan
juga selama Anda kembali.

## Upgrade ke 1.36
<!-- sha256:6a4028c1042c -->

Bagian ini untuk aplikasi yang berjalan di Daravel 1.35.x, baik yang berhenti di 1.36
maupun yang lanjut ke versi sesudahnya. Semua perubahan yang tidak kompatibel di 1.36
disebutkan di sini. Setiap butir diawali dengan apa yang harus dikerjakan atau apa yang
kini berlaku, dan berlaku untuk Anda hanya bila Anda memakai apa yang disebutnya. 1.36
mensyaratkan Dart 3.14 atau lebih baru, sama seperti 1.35. Aplikasi yang masih di 1.34
mengerjakan [Upgrade ke 1.35](#upgrade-ke-135) di bawah lebih dulu.

Langkah-langkahnya sama dengan [yang di atas](#langkah-langkahnya). Untuk berhenti di
1.36, tulis sendiri `">=1.36.0 <1.37.0"` untuk semua package Daravel, lalu jalankan
`dart pub upgrade`: `^1.36.0` juga mengambil versi sesudahnya. 1.36 tidak membawa
migration sendiri, dan tidak ada pengaturan yang harus diubah.

Restart server pada deploy pertama, jangan memakai swap: supervisor dari 1.35 tidak bisa
memberi tahu `bin/server serve:swap` bagaimana swap itu berakhir. Mulai deploy berikutnya
perintah itu bisa Anda pakai, asalkan `bin/server.dart` meneruskan argumennya
(`Application.serveWith(createApp, arguments: args)`)
([Deployment](deployment.md#menunggu-hasilnya)).

Periksa dua hal lebih dulu. Compiler dan start tidak melaporkannya, dan test hanya
melaporkannya bila melewati tempatnya:

- **Closure `async` yang membangun query.** Kini ditolak. Sebelumnya, kondisi yang
  ditambahkan setelah `await` pertamanya tidak ikut ke dalam query
  ([di bawah](#136-yang-gagal-saat-berjalan)).
- **Hook `Gate.after` yang mengembalikan `true`.** Hook itu tidak lagi membuka apa yang
  ditolak policy, jadi user yang mengandalkannya mendapat `403`
  ([di bawah](#136-yang-gagal-saat-berjalan)).

### 1.36: yang bisa menghentikan start
<!-- sha256:90e6d44ab8e2 -->

- **Tambahkan case untuk nilai baru di `switch` atas semua jenis `Cast`, atau atas
  `SchemaDifferenceKind` milik `dartisan_cli`**: `EncryptedCast()`, atau
  `SchemaDifferenceKind.onUpdate`
  (`git grep -nwE "JsonCast|missingTable" -- '*.dart'`). Tanpa case itu atau default,
  `switch`-nya tidak lagi bisa dikompilasi; `dart analyze` menyebutkannya.

### 1.36: yang gagal saat berjalan
<!-- sha256:25d193388bf7 -->

- **Ambil nilainya sebelum query, bukan di dalam closure `async` yang membangun query
  itu.** Closure yang membangun query atau tabel dan menghasilkan `Future` menjadi
  `ArgumentError` sebelum query-nya berjalan. Dulu diterima, tetapi tidak ada yang
  menunggunya: apa yang ditambahkannya setelah `await` pertama hilang, sehingga `SELECT`
  memberi baris milik orang lain dan `DELETE` menghapus terlalu banyak. Periksa juga apa
  yang selama ini dikerjakan tempat seperti itu. Ini berlaku untuk grup `where` dan
  `whereNot`, `when`, `unless`, `tap`, join, scope, `whereHas`, `withCount` dan agregat
  lainnya, eager load, `Schema.create` dan `Schema.table` (`migrate` berhenti di sana),
  `where` milik `Rules.unique` dan `Rules.exists`, `constrain` milik `daravel_scout`, dan
  `customSorts` milik `daravel_teorion`. Closure `async` tanpa `await` juga ditolak,
  begitu pula yang mengembalikan `Future` dari sebuah query, misalnya
  `tap((q) => q.count())`. Closure yang memang ditunggu tetap seperti semula: `chunk`,
  `chunkById`, `DB.transaction` ([Database](database.md#kondisi-bersarang)). Pencarian ini
  mengenal nama parameter yang lazim; tambahkan nama yang Anda pakai:

  ```bash
  git grep -nE "\((q|query|sub|builder|join|t|table|(QueryBuilder|JoinBuilder|Blueprint|ModelQuery<[A-Za-z]+>) [a-z]+)(, *(List<Object\?> )?[a-z_]+)?\) (async|=>.*\.(count|exists|first|get|pluck|update|delete|insert)\()" -- '*.dart'
  ```
- **Pindahkan hook `Gate.after` yang mengizinkan sesuatu ke `Gate.before`**
  (`git grep -nE "\.after\(" -- '*.dart'`). Hook yang mengembalikan `true`
  tidak lagi membuka apa yang ditolak policy, ability, atau hook `before`, seperti di
  Laravel; dulu apa yang dikembalikannya menggantikan jawaban apa pun. Di `before`,
  kembalikan `true` untuk user yang diizinkan dan `null` untuk semua yang lain, karena
  `false` di sana menolak segalanya bagi mereka. Hook `after` masih mengizinkan bila tidak
  ada yang menjawab (ability-nya tidak didefinisikan, atau callback atau method policy-nya
  mengembalikan `null` atau tidak ditulis), dan masih bisa menolak yang tadinya diizinkan
  ([Otorisasi](auth.md#otorisasi)).
- **Baca nilainya lebih dulu bila subquery-nya ada di database lain**:
  `final ids = await reports.pluck('id')`, lalu `whereIn('id', ids)`. Subquery yang dibuat
  untuk database lain menjadi `ArgumentError`, juga yang dibuat `whereHas`, `withCount`, dan
  agregat lainnya untuk model yang punya `connection` sendiri. Dulu yang dibaca adalah tabel
  bernama sama di koneksi query itu, atau query-nya gagal karena tabelnya tidak ada. Periksa
  subquery dan relasi yang memakai salah satu koneksi yang ditemukan ini:

  ```bash
  git grep -nE "\bconnection: |ACTIVITY_LOGGER_DB_CONNECTION"
  ```

  Cari `ACTIVITY_LOGGER_DB_CONNECTION` juga di `.env` server: dengan pengaturan itu,
  `whereHasMorph('causer', ...)` pada activity log termasuk query seperti ini. Dua koneksi
  ke satu server dan satu database tidak bermasalah; replika dengan nama host sendiri
  dianggap server lain, jadi tulis subquery-nya di koneksi query itu. Di test, dua database
  `:memory:` dihitung dua, dan koneksi yang tidak dikonfigurasi menjadi `ConfigException`
  ([Database](database.md#query)).
- **Beri model `keyType: .string` bila tabelnya berisi key yang bukan UUID atau ULID**, lalu
  isi sendiri key-nya (`git grep -nE "keyType: .*\.(uuid|ulid)" -- '*.dart'`). Route yang
  mengikat model dengan key `.uuid` atau `.ulid` menjawab `404` untuk nilai lain, atau
  memanggil `missing` milik route itu, tanpa bertanya ke database, seperti di Laravel. Dulu
  baris seperti itu ditemukan, misalnya yang ditulis seeder dengan id `admin`.
- **Sebutkan `useCurrentOnUpdate()` di migration bila Laravel membuat kolomnya dengan itu**
  (`git grep -niE "schema:diff|on update current_timestamp"`):
  `table.timestamp('seen_at').useCurrent().useCurrentOnUpdate()`. Di MySQL dan MariaDB,
  `dartisan schema:diff` kini melaporkan `on update` untuk kolom yang memilikinya hanya di
  salah satu dari kedua database, atau dengan presisi lain, dan berakhir dengan 1; dulu
  bedanya tidak terlihat. Database yang dibangun Daravel tanpa itu mempertahankan waktu lama
  saat ada update. `defaultRaw('CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP')` tetap
  berjalan: pakai salah satu, jangan keduanya
  ([Database](database.md#modifier-kolom-yang-bergantung-pada-database)).
- **`daravel_excel`: workbook yang rusak bisa menjadi `ZipFormatException`**
  (`git grep -nE "Excel\.(import|toArray)\(|XlsxReader" -- '*.dart'`): yang berisi elemen
  ekstensi yang tidak ditutup, atau lebih dari 64 prefix untuk elemennya sendiri. Dulu
  workbook seperti itu dibaca. Tangkap exception itu di tempat user mengunggah file.

### 1.36: yang memberi hasil lain, tanpa error
<!-- sha256:219a839bfdb0 -->

- **Urutkan tabel dengan key `.ulid` menurut `created_at` bila kedua ejaan ditulis ke
  sana.** Key baru, termasuk milik access token, ditulis dengan huruf kecil, seperti yang
  ditulis `HasUlids` di Laravel; dulu dengan huruf besar. Baris dengan id lama tetap
  ditemukan dengan id-nya. SQLite, dan PostgreSQL dengan collation `C`, mengurutkan id baru
  sesudah id lama, jadi urutannya tetap menurut umur, tetapi tidak selama worker 1.35 atau
  aplikasi Laravel menulis ke tabel yang sama. Periksa juga pola yang hanya menerima huruf
  besar, di klien juga: route dengan pola itu menjawab `404` untuk setiap key baru. Periksa
  pula kode yang membandingkan dengan `Str.ulid()`, yang tetap memakai huruf besar
  ([ORM](orm.md#uuid-dan-ulid)):

  ```bash
  git grep -nE "keyType: .*\.ulid|HJKMNP|\[(0-9A-Z|A-Z0-9)\]"
  ```
- **Di observer `creating`, isi key Anda sendiri selalu, bukan hanya bila belum ada**
  (`git grep -nw "creating" -- '*.dart'`). Model baru dengan key `.uuid` atau `.ulid` sudah
  memilikinya di sana, seperti di Laravel; dulu `null`, jadi `post.id ??= ...` tidak lagi
  mengisi key Anda.
- **Periksa apa yang terjadi sesudah `Gate.any`, `none`, dan `denies` bila sebuah policy
  atau ability melempar `AuthorizationException`, atau memanggil `Gate.authorize` sendiri**
  (`git grep -nE "AuthorizationException|\.authorize\(" -- '*.dart'`). Ketiganya menjawab
  bahwa aksinya ditolak, seperti di Laravel, begitu pula `Gate.allows`, `check`, dan
  `inspect`. Dulu exception itu diteruskan dan mengakhiri request dengan `403`; kini
  request-nya berlanjut: `Gate.any(['update', 'view'])` juga menanyakan `view`, sedangkan
  `Gate.none(['banned'])` dan `Gate.denies('banned')` bernilai `true`. `catch` di
  sekitarnya tidak lagi berjalan. `Gate.authorize` tetap melemparnya.
- **Bandingkan dengan `true` bila Anda memanggil method sebuah policy sendiri, tanpa Gate**
  (`git grep -nE "Policy\(\)\." -- '*.dart'`). Method `Policy` yang tidak Anda tulis
  mengembalikan `null`; dulu `false`. Gate menolak keduanya.
- **`daravel_excel`: hapus 1.462 hari yang ditambahkan sendiri oleh sebuah impor**
  (`git grep -nE "ExcelDate\.|date1904|1462" -- '*.dart'`). Di dalam impor workbook yang
  menghitung harinya sejak 1904, sebuah opsi di Excel untuk Mac, `ExcelDate.toDateTime` dan
  `ExcelDate.fromDateTime` kini memakai sistem itu, seperti di Laravel Excel. Dulu tanggalnya
  terlalu awal empat tahun satu hari, dan tetap begitu di baris yang sudah tersimpan. Tulis
  `date1904: false` di dua tempat dalam impor seperti itu: untuk tanggal dari workbook lain
  yang dibacanya dengan `Excel.toArray` (`date1904: await Excel.date1904(other)` bila sistem
  workbook itu bisa yang mana saja), dan untuk angka yang dibuatnya dari sebuah tanggal lalu
  diberikan ke ekspor atau `XlsxWriter`, kecuali Anda memberikan `DateTime`-nya sendiri.
  `date1904:` yang ditulis eksplisit tetap berlaku, dan job yang dikirim impor itu tidak
  berubah ([Excel](excel.md)).
- **`daravel_excel`: sel tidak lagi memuat cara membaca teksnya**, misalnya furigana pada nama
  Jepang; dulu `XlsxReader` menambahkannya ke teks inline. Jadi impor yang mencari baris
  dengan teks seperti itu tidak menemukan baris yang disimpan impor sebelumnya. Apa yang
  ditulis Excel untuk ekstensinya juga dilewati: karena itulah `XlsxReader.date1904` dulu
  umumnya `false` untuk workbook bersistem 1904 dari Excel 2013 atau lebih baru.
- **Isi `Context` dengan apa yang berlaku untuk seluruh queue worker sebelum worker itu
  mulai** (`git grep -nE "Job(Processing|Processed|Failed)|QueueWorker\(" -- '*.dart'`). Apa
  yang ditambahkan listener event-event ini hilang bersama job-nya, seperti di Laravel; dulu
  tetap ada untuk job berikutnya dan di entri log worker. `schedule:work` melakukan hal yang
  sama setiap menit untuk kondisi task-nya. Beri masing-masing dari dua `QueueWorker` yang
  Anda jalankan sendiri sebuah scope, `app.run(() => worker.run(...))`: di satu scope, akhir
  job yang satu menghapus apa yang ditambahkan listener yang lain
  ([Context](background.md#context)).
- **`JwksVerifier`: periksa seberapa sering provider Anda mengizinkan kuncinya diambil**
  (`git grep -nE "JwksVerifier|refetchInterval" -- '*.dart'`). Token dengan `kid` yang tidak
  dikenal bisa menyebabkan 6 pengambilan per menit untuk setiap isolate dan container
  aplikasi; dulu satu. Kunci baru milik provider ditolak paling lama sekitar 10 detik, bukan
  lagi sampai satu menit. Dengan `refetchInterval: const Duration(minutes: 6)` kembali
  menjadi satu pengambilan per menit
  ([JWKS](auth.md#token-dari-identity-provider-rs256-jwks)).
- **`SseStateChannel`: tangkap error sebuah `publish` di zone yang memanggilnya**
  (`git grep -n "SseStateChannel" -- '*.dart'`), jadi untuk `publish` dari sebuah listener, di
  zone tempat `listen` dipanggil. Ke sanalah perginya error dari `publish` yang menunggu
  giliran; dulu ke zone milik `publish` yang berjalan sebelumnya.
- **`Response.sse`: kirim `id` pada setiap event bila klien tidak boleh kehilangan satu
  pun**, lalu lanjutkan dari `Last-Event-ID` saat klien itu kembali
  (`git grep -nE "Response\.sse\(" -- '*.dart'`). Klien yang diputus karena lambat menerima
  sisa event yang sedang diambilnya, lalu `retry: 1000`; event yang menunggu di belakangnya
  dibuang, sedangkan dulu masih diterimanya bila ia membaca lagi
  ([Respons](responses.md#server-sent-events-dan-websocket)).
- **Dengan `APP_PROCESSES` di atas 1, tautkan satu `storage/` ke setiap rilis**
  (`git grep -n "APP_PROCESSES"`, dan di pengaturan server). Server kini menyimpan
  `server-<port>.json` dan `server-<port>.lock` di `storage/framework`, untuk `serve:swap`
  dan `doctor --live`; server yang tidak bisa menulisnya tetap berjalan seperti semula, dengan
  peringatan di log. Queue dan scheduler tertanam (`SERVER_EMBED_*`) dari rilis yang dimulai
  sebuah swap baru bekerja setelah rilis itu mengambil alih; dulu sudah bekerja di samping
  milik rilis yang masih melayani ([Deployment](deployment.md#menunggu-hasilnya)).
- **Hapus pengaturan `MALLOC_` dari unit atau container** (`git grep -n "MALLOC_"`, dan di
  server), bila Anda mengambilnya dari versi panduan ini yang lebih lama. Di Linux dengan
  glibc, server, `queue:work`, `schedule:work`, dan `horizon` kini mengembalikan sendiri
  memori bekas unggahan dan unduhan besar; dulu, tanpa pengaturan itu, memorinya tetap
  dipegang. Apa yang diatur di environment tetap berlaku, dan `MEMORY_GIVE_BACK=false`
  membiarkan glibc apa adanya ([Deployment](deployment.md#vps-dengan-systemd-dan-caddy)).

### 1.36: nama baru
<!-- sha256:031ee447f98f -->

- **`Subquery`, `EncryptedCast`, dan `StringEncrypter`** baru di `package:daravel`, dan
  `ServeSwapCommand` di `package:dartisan_cli`. Ganti nama milik Anda, atau sembunyikan nama
  dari package di import-nya, bila `dart analyze` melaporkan bentrok.
- **`extension` buatan sendiri yang menambahkan apa yang kini dimiliki class-nya tidak dipakai
  lagi**, dan tidak ada yang melaporkannya: `useCurrentOnUpdate()`, `charset()`, dan
  `collation()` pada kolom, `charset()` dan `collation()` pada tabel, atau
  `encryptStringSync()` pada `Encrypter`. Hapus milik Anda
  (`git grep -nE "extension (.* )?on (ColumnDefinition|Blueprint|Encrypter)" -- '*.dart'`).

### Kembali ke 1.35
<!-- sha256:7c2d09460016 -->

Kode Anda kembali bersama package-nya, karena kode yang memakai sesuatu yang baru, misalnya
`Cast.encrypted`, `uniqueIds`, atau `useCurrentOnUpdate()`, tidak bisa dikompilasi dengan 1.35,
dan `ExcelDate` tanpa `date1904: true` di sana kembali membaca impor bersistem 1904 sebagai
sistem 1900.

- **Di server**, arahkan `current` ke rilis sebelumnya, lalu restart server, worker, dan
  scheduler ([Deployment](deployment.md#vps-dengan-systemd-dan-caddy)). Jangan memakai swap
  untuk itu, baik dengan `serve:swap` maupun dengan skrip deploy yang kembali lewat swap:
  supervisor-nya akan tetap milik 1.36, dan `bin/server` dari 1.35 tidak mengenal
  `serve:swap`.
- **Di file unit**, kembalikan `ExecReload=/bin/kill -HUP $MAINPID` bila Anda memakai swap
  dengan `APP_PROCESSES` di atas 1. Hapus `ExecReload` untuk server satu proses, yang di 1.35
  berhenti karena `SIGHUP`. Kembalikan pengaturan `MALLOC_` bila dulu ada. Lalu jalankan
  `sudo systemctl daemon-reload` sebelum restart.
- **Di `.env`** tidak ada yang perlu dihapus: 1.35 mengabaikan `SERVER_SWAP`,
  `SHUTDOWN_REPORT_FORCED`, dan `MEMORY_GIVE_BACK`. Server dengan `SERVER_SWAP=true`
  dijalankannya sebagai satu proses di `APP_PORT`, jadi proxy harus tetap mencantumkan port
  itu.
- **Di project**, kembalikan revisi dari sebelum upgrade beserta `pubspec.yaml` dan
  `pubspec.lock`-nya, lalu jalankan `dart pub get --enforce-lockfile`. Bundle yang dibangun
  dengan 1.36 tidak boleh di-deploy lagi: build ulang.

1.36 tidak membawa migration sendiri, jadi tidak ada yang perlu di-rollback. Server dan worker
dari kedua versi bisa berjalan berdampingan di satu database dan satu Redis selama Anda
berpindah, dan selama Anda kembali. Ketahui apa yang tidak mereka bagi:

- **Kolom dengan `Cast.encrypted` atau `Cast.encryptedJson`.** 1.35 tidak punya cast itu. Model
  di sana memberi teks terenkripsi seperti yang tersimpan, dan menulis teks biasa, yang
  kemudian tidak bisa didekripsi 1.36 (`DecryptException` saat atributnya dibaca). Mulailah
  memakai cast ini setelah semua proses menjalankan 1.36. Setelah kembali, baca kolom seperti
  itu dengan `await Crypt.decryptString(...)` dan tulis dengan
  `await Crypt.encryptString(...)`, yang sudah ada di 1.35.
- **Kolom `uniqueIds`.** 1.35 tidak mengisinya. Insert gagal bila kolomnya tidak boleh null: isi
  id-nya di observer `creating` di sana.
- **Key ULID.** 1.35 kembali menulisnya dengan huruf besar, dan tetap menemukan yang berhuruf
  kecil. Di SQLite, dan di PostgreSQL dengan collation `C`, baris barunya lalu terurut sebelum
  baris dari 1.36: urutkan menurut `created_at`.
- **`storage/framework/server-<port>.json`.** 1.35 tidak menulis dan tidak membacanya. File itu
  atau `.lock` yang ditinggalkan 1.36 di sana tidak mengganggu.

## Upgrade ke 1.35
<!-- sha256:88d47022cdc2 -->

Bagian ini untuk aplikasi yang berjalan di Daravel 1.34.x, baik yang berhenti di 1.35
maupun yang lanjut ke versi sesudahnya. Semua perubahan yang tidak kompatibel di 1.35
disebutkan di sini. Setiap butir diawali dengan apa yang harus dikerjakan atau apa yang
kini berlaku, dan berlaku untuk Anda hanya bila Anda memakai apa yang disebutnya. 1.35
mensyaratkan Dart 3.14 atau lebih baru, sama seperti 1.34. Aplikasi yang masih di 1.33
mengerjakan [Upgrade ke 1.34](#upgrade-ke-134) di bawah lebih dulu.

Langkah-langkahnya sama dengan [yang di atas](#langkah-langkahnya). Untuk berhenti di
1.35, tulis sendiri `">=1.35.0 <1.36.0"` untuk semua package Daravel, lalu jalankan
`dart pub upgrade`: `^1.35.0` juga mengambil versi sesudahnya. 1.35 tidak membawa
migration sendiri, dan tidak ada pengaturan yang harus diubah.

Periksa dua hal lebih dulu. Compiler, test, dan start tidak melaporkannya:

- **Klien yang menggabungkan base URL dengan path.** `https://api.example.com/` dan
  `/posts` menjadi `//posts`, yang kini dijawab `404`
  ([di bawah](#135-yang-gagal-saat-berjalan)).
- **Kolom `TINYINT(1)` dan `BIT` di MySQL dan MariaDB.** Kini yang terbaca adalah angka
  yang disimpannya ([di bawah](#135-yang-memberi-hasil-lain-tanpa-error)).

### 1.35: yang bisa menghentikan start
<!-- sha256:68bdcf0f565f -->

- **Ambil satu segmen path utuh sebagai satu parameter.** Route dengan parameter di
  samping teks tetap atau parameter lain, seperti `/files/{name}.{ext}` atau
  `/@{user}`, menjadi `ArgumentError` saat didaftarkan. Dulu route itu terdaftar, tetapi
  `routeParams['name']` tidak pernah ada. Tulis `/files/{file}` dengan
  `where('file', ...)`, lalu bagi nilainya di handler. Errornya menyebut path-nya; untuk
  menemukan semuanya sekaligus:

  ```bash
  git grep -nE "[A-Za-z0-9@._~-]\{[A-Za-z0-9_]+[?*]?\}|/\{[A-Za-z0-9_:]+[?*]?\}[A-Za-z0-9@._~{-]|/:[A-Za-z0-9_]+[.:]" -- '*.dart'
  ```
- **Berikan form request langsung ke route bertipenya**
  (`git grep -nE "\.validates\(|(post|put|patch|delete)Validated\(" -- '*.dart'`).
  `postValidated`, `putValidated`, `patchValidated`, atau `deleteValidated` dengan form
  request lain di `.validates(...)` menjadi `StateError` saat didaftarkan. Dulu yang ada
  di `.validates` menggantikan milik route itu sendiri, sehingga `authorize()`-nya tidak
  ditanya.
- **Ganti nama anggota `embed` di `Mailable`** (`git grep -nw "embed" -- '*.dart'`).
  `Mailable` kini punya method bernama itu, yang menaruh gambar di dalam pesan
  ([Mail](mail.md)), jadi anggota dengan signature lain tidak lagi bisa dikompilasi.
- **MariaDB: `foreignUuid()` baru ke id lama memerlukan `CHAR(36)`**
  (`git grep -n "foreignUuid(" -- '*.dart'`). Dengan driver `mariadb` di 10.7 atau lebih
  baru, `uuid()`, `foreignUuid()`, dan `uuidMorphs()` membuat kolom `UUID`, bukan lagi
  `CHAR(36)`, padahal MariaDB hanya menghubungkan kolom yang tipenya sama: migration-nya
  gagal. Untuk id yang dibuat sebelum 1.35, tulis:

  ```dart
  table.char('user_id', length: 36);
  table.foreign(['user_id']).references('id').on('users');
  ```

  Di tempat semua migration dijalankan lagi, misalnya database untuk test, semua kolom
  itu menjadi `UUID`. Kolom seperti itu menolak teks yang bukan UUID, dan mengembalikan
  huruf besar sebagai huruf kecil
  ([Database](database.md#tipe-yang-bergantung-pada-database)).
- **`arguments: args` untuk `serveWith` boleh Anda tambahkan sendiri.** Dengan itu,
  server hasil kompilasi yang diberi argumen mengatakannya dan berakhir dengan exit code
  64; tanpa itu, argumennya diabaikan seperti semula. Periksa dulu apa yang menjalankan
  server: unit file atau container yang memberi argumen tidak lagi bisa menjalankannya.

### 1.35: yang gagal saat berjalan
<!-- sha256:e61a28f91d91 -->

- **Hilangkan satu garis miring di tempat klien menggabungkan base URL dengan path.**
  Path dengan segmen kosong sebelum akhirnya (`//posts`, `/api//posts`) dijawab `404`,
  seperti di Laravel; dulu sampai ke route `/posts`. Hanya route yang mengambil sisa path
  (`{path*}`, atau batasan seperti `.*`) yang masih menjawabnya. Garis miring di akhir
  tetap tidak berpengaruh. Di kode dan pengaturan setiap klien, cari base URL yang
  diakhiri garis miring, dan di access log cari `//`:

  ```bash
  git grep -nE 'https?://[A-Za-z0-9.:_/-]+/([^A-Za-z0-9.:_/{#?%$-]|$)'
  ```
- **Selesaikan `.` dan `..` sebelum mengirim path.** Path dengan segmen seperti itu, juga
  yang ditulis `%2e`, dijawab `400` di setiap engine. Browser dan sebagian besar HTTP
  client sudah menyelesaikannya sendiri ([Routing](routing.md)).
- **Akhiri setiap baris pada body yang chunked dengan CRLF.** Klien yang menulis sendiri
  chunk-nya dengan LF kini juga diputus koneksinya di `dart:io`, seperti di engine native.
- **Sebutkan method yang dimiliki route di `_method` dan `X-HTTP-Method-Override`**
  (`git grep -niE "_method|x-http-method-override"`, juga di klien). Kata yang tidak
  dimiliki route mana pun (`FOO`) dijawab `405`, dan yang bukan kata (`P-T`) `400`; dulu
  route `POST`-nya yang berjalan. Nilai kosong, `GET`, `HEAD`, `OPTIONS`, `CONNECT`, dan
  `TRACE` tetap diabaikan.
- **Periksa parameter `integer`, `numeric`, `alpha`, `alpha_num`, `alpha_dash`, `url`, dan
  `uuid`: kini parameter itu berlaku.** Dulu diabaikan. `url:https` menolak `http://…`,
  `integer:strict` menolak `'5'` dari form atau query, `alpha:ascii` menolak `é`, dan
  `url:ftp` menerima `ftp`, tidak lagi `http`. `dartisan lint` melaporkan parameter yang
  tidak dikenal rule-nya (`uuid:v4`) ([Validasi](validation.md)). Untuk menemukannya:

  ```bash
  git grep -nE "[^A-Za-z_](integer|numeric|alpha|alpha_num|alpha_dash|url|uuid):[A-Za-z0-9]" -- '*.dart'
  ```
- **Tanda kutip ganda di sekitar parameter rule tidak lagi menjadi bagian dari nilainya**
  (`git grep -nE '[a-z_]:([^ ]*,)?[!-#]' -- '*.dart'`). `in:"a"` menerima `a`, dulu `"a"`.
  Dengan begitu sebuah parameter bisa berisi koma: `in:"red, dark",blue`. Tanda kutip yang
  memang bagian dari nilainya ditulis dua kali: `in:"6"" pipe"` menerima `6" pipe`.
- **Backslash sebelum titik di kunci rule membuat titik itu bagian dari kunci**
  (`git grep -nE "[A-Za-z_*][\\]\.[A-Za-z_*]" -- '*.dart'`, yang juga menampilkan regular
  expression). `r'a\.b'` adalah kunci `a.b` di input itu sendiri; dulu kunci `b` di bawah
  kunci `a\`. Hal yang sama berlaku untuk field yang disebut sebuah rule.
- **Baca `list<T>()` dari data tervalidasi dengan tipe yang dijamin rule-nya**
  (`git grep -n "\.list<" -- '*.dart'`). Semua isinya dikonversi sekaligus, jadi
  `list<int>('ids')` bisa dipakai untuk form, dan isi yang bukan `T` menjadi `StateError`
  saat dipanggil. Dulu baru gagal saat isinya dipakai. Hasilnya daftar baru: apa yang
  Anda tulis ke dalamnya tidak lagi muncul di data tervalidasi.
- **MySQL dan MariaDB: naikkan `DB_QUERY_TIMEOUT` bila sebuah `COMMIT` bisa berlangsung
  lebih lama** dari nilai itu ditambah lima detik, misalnya saat ada backup yang memegang
  `FLUSH TABLES WITH READ LOCK`. Hasilnya kini
  [`UnknownCommitException`](database.md#saat-tidak-ada-yang-tahu-apakah-sudah-di-commit),
  dan koneksinya ditutup; dulu ditunggu selama apa pun.
- **MySQL dan MariaDB: `SELECT` di dalam transaksi kehilangan koneksinya setelah waktu
  yang sama**, beserta transaksinya, seperti `SELECT` di luar transaksi. Biasanya server
  sudah menghentikannya lebih dulu. Itu tidak terjadi bila Anda memasang
  `max_execution_time` atau `max_statement_time` yang lebih panjang di luar transaksi,
  misalnya di `onConnectionOpen` (`git grep -niE "max_(execution|statement)_time"`), dan
  di MySQL juga tidak untuk stored function yang menulis. Naikkan `DB_QUERY_TIMEOUT` di
  sana, atau beri statement-nya hint: `/*+ MAX_EXECUTION_TIME(600000) */`
  ([Database](database.md#statement-timeout-di-mysql-dan-mariadb)).
- **MariaDB: statement yang dihentikan server pada `DB_QUERY_TIMEOUT` menjadi
  `StatementTimeoutException`, juga bila MariaDB tidak memberi error.** Dulu, setelah
  server sempat berhenti total, sebagian dijawab seolah-olah tidak menemukan apa pun:
  tanpa baris, hitungan 0, tidak ada baris yang berubah.
- **`daravel_permission`: beri setiap model alias bila memakai
  `Relation.enforceMorphMap`** (`git grep -n "enforceMorphMap(" -- '*.dart'`). Memberi
  role atau permission ke model tanpa alias kini melempar error, seperti di Laravel; dulu
  class-nya yang disimpan.
- **`daravel_permission`: bilangan bulat adalah id permission**
  (`git grep -nE "(givePermissionTo|revokePermissionTo|syncPermissions)\(" -- '*.dart'`).
  Di ketiga method ini dulu angka dibaca sebagai nama permission. Teks yang berisi angka
  tetap sebuah nama.
- **`daravel_payments`: tangkap `ServiceUnavailableHttpException` di sekitar pemanggilan
  `handleWebhook` milik Anda sendiri** (`git grep -n "handleWebhook(" -- '*.dart'`).
  Itulah yang dilempar gateway yang key-nya belum lengkap, dengan `ConfigException`
  sebagai `cause`-nya; dulu `ConfigException` itu sendiri yang dilempar. Gateway-nya
  mendapat `503`, tidak lagi `500`.

### 1.35: yang memberi hasil lain, tanpa error
<!-- sha256:9c4f5aa28c47 -->

- **Periksa setiap route yang batasannya mengizinkan garis miring** (`.*`, `.+`, `[^.]+`,
  `\S+`, `pattern` untuk seluruh router, `whereIn` dengan nilai yang berisi garis miring).
  Parameternya mengambil beberapa segmen, seperti di Laravel, jadi route itu juga menjawab
  path yang lebih dalam, dan `/{any}` juga menjawab `/`, yang dulu tidak dijawab route mana
  pun: `404`, atau `405` untuk path sebuah route `POST`, atau sampai ke route fallback atau
  `withUpstream`. Yang dulu dijawab route lain atau file `withStatic` tetap dijawab
  olehnya. Agar tetap satu segmen, tulis `[^/]+`. Pencarian ini juga menampilkan query
  dengan teks seperti itu:

  ```bash
  git grep -nE "(where|pattern)\('[A-Za-z0-9_]+', *r?'.*([.][*+]|\[\^|[\\][SDW]|/)" -- '*.dart'
  ```
- **Klien yang menginginkan JSON perlu menyebutnya paling awal di `Accept`**
  (`git grep -niE "accept.{0,6}:.*,.*json"`, juga di klien). Dengan
  `Accept: text/html, application/json`, klien mendapat apa yang didapat browser: redirect
  untuk tamu atau form yang tidak valid, dan halaman error HTML di mode debug. Dulu cukup
  bila JSON disebut di mana saja. Yang menentukan adalah tipe dengan `q` tertinggi, dan
  bila ada beberapa, yang pertama. Klien yang hanya mengirim `application/json` tidak
  terpengaruh.
- **Bandingkan boolean dengan `data.boolean('flag')`, bukan sebagai teks**
  (`git grep -nE "[!=]= *'(true|false)'" -- '*.dart'`). `string` dan `maybeString` dari
  data tervalidasi menghasilkan `'1'` untuk true dan `''` untuk false, seperti PHP, dan
  `'10'` untuk `10.0` di JSON. Dulu `'true'`, `'false'`, dan `'10.0'`.
- **`request.integer('flag')` dan `request.float('flag')` menghasilkan 1 atau 0 untuk
  boolean**, seperti di Laravel. Dulu hasilnya nilai fallback.
- **Tambahkan `required` pada field lainnya bila field itu harus ada.** Dengan
  `date_format` pada sebuah field, `before:other`, `after:other`, dan sejenisnya lolos
  selama `other` tidak ada atau `null`, seperti di Laravel; dulu gagal. Untuk
  menemukannya:

  ```bash
  git grep -nE "date_format:[^']*(before|after)|(before|after)[^']*date_format:" -- '*.dart'
  ```
- **Tulis `uuid:4` bila yang dimaksud adalah id versi itu**
  (`git grep -nwE "uuid" -- '*.dart'`). `uuid` saja juga meloloskan UUID nil dan GUID
  lama, seperti di Laravel; dulu hanya versi 1 sampai 8.
- **`in` menerima boolean dan angka menurut teks yang diberikan PHP**: `in:1,0` menerima
  `true`, dan `in:1` menerima `1.0` di JSON. Dulu keduanya ditolak. Tidak ada nilai yang
  dulu diterima lalu kini ditolak.
- **Kunci kosong ikut dihitung dalam path sebuah nilai.** `distinct` juga membandingkan
  nilai di bawah kunci seperti itu, yang dulu lolos. `except` milik
  `TrimStringsMiddleware`, atau input transformer buatan sendiri, melihat path lengkapnya:
  `.password`, bukan `password`, untuk `{"": {"password": …}}`.
- **MySQL dan MariaDB: beri cast `boolean` pada `TINYINT(1)` yang Anda bandingkan dengan
  1**, bila isinya bisa selain 0 dan 1. Cast itu bernilai true untuk setiap angka selain
  0. Kolom seperti itu kini terbaca sebagai angka yang disimpannya, seperti di Laravel.
  Dulu setiap angka di atas 0 terbaca 1 dan yang di bawahnya 0, jadi status 2 menjadi 1 di
  query, di model, dan di JSON-nya. Kolom-kolomnya:

  ```sql
  SELECT table_name, column_name, column_type FROM information_schema.columns
  WHERE table_schema = DATABASE()
    AND (data_type = 'bit' OR column_type LIKE 'tinyint(1)%');
  ```

  Perbandingan dengan 0 atau 1, dan kode yang membaca byte pertama sebuah `BIT` (butir
  berikutnya):

  ```bash
  git grep -nE "\['[A-Za-z_]+'\](\[0\]| *[!=]= *[01]\b)" -- '*.dart'
  ```
- **MySQL dan MariaDB: baca `BIT` sebagai angka**, `row['flags']` sebagai ganti
  `row['flags'][0]`. Dulu hasilnya daftar byte. Di atas 2^63 - 1 hasilnya `BigInt`.
  Jalankan lagi `dartisan model:sync` untuk model dengan kolom seperti itu: accessor-nya
  kini `int`. Penulisan tetap menerima byte. Beberapa ekspresi atas `BIT` memerlukan
  `+ 0` ([Database](database.md)).
- **MySQL dan MariaDB: `DATETIME`, `TIMESTAMP`, atau `TIME` punya angka pecahan detik
  sebanyak yang dimiliki kolomnya**, seperti di Laravel: `2026-02-28 13:14:15.120` untuk
  `DATETIME(3)`. Dulu query dengan binding memberi enam angka, atau tidak satu pun bila
  semuanya nol. Periksa kode dan klien yang membandingkan atau memotong teks ini.
- **MySQL dan MariaDB: kirim `'$number'` bila sebuah `BigInt` dimaksudkan sebagai teks**
  (`git grep -nw "BigInt" -- '*.dart'`). `BigInt` kini dikirim sebagai angka bila muat di
  `BIGINT`; dulu sebagai teks. Yang dimaksud adalah teks bila Anda membandingkannya dengan
  kolom teks atau path JSON, menyimpannya sebagai teks di bawah path JSON, atau menyebut
  anggota `ENUM` atau `SET`. Tanpa itu, yang ditemukan atau disimpan bisa lain, tanpa
  error. Kolom JSON utuh dan `JSON_CONTAINS` di MySQL menolak angka
  ([Database](database.md)).
- **PostgreSQL: pakai `whereLike()` atau `'ilike'` untuk mencari di `citext` tanpa
  membedakan huruf besar dan kecil** (`git grep -n ", *'like'," -- '*.dart'`).
  `where(column, 'like', ...)` membandingkan teks kolomnya, seperti di Laravel, jadi huruf
  besar dan kecil dibedakan; `char(n)` dibandingkan tanpa spasi pengisinya. `text` dan
  `varchar` tetap seperti semula.
- **Migration: `float()` baru adalah double, `uuid()` baru di MariaDB adalah `UUID`**
  (`git grep -nE "\.(float|uuid|foreignUuid|uuidMorphs|nullableUuidMorphs)\(" -- '*.dart'`).
  Tabel yang sudah ada mempertahankan tipenya, dan `dartisan schema:diff` melaporkan
  bedanya. Ubah kolomnya di migration baru, `table.float('ratio').change()`, atau tulis
  migration lama sesuai tabelnya: `table.float('ratio', precision: 24)`,
  `table.char('id', length: 36)`.
- **Migration di MySQL dan MariaDB: tulis setiap backslash di nilai default atau nilai
  enumeration satu kali**
  (`git grep -nE "(defaultTo|enumeration)\(.*[\\][\\]" -- '*.dart'`; di teks tanpa `r`,
  `\\` berarti satu). Dua backslash menjadi dua bila migration-nya dijalankan lagi untuk
  database baru; dulu satu di antaranya hilang. Di koneksi yang `modes`-nya berisi
  `NO_BACKSLASH_ESCAPES`, beri nilai default-nya dengan `defaultRaw()`. Tabel yang sudah
  ada mempertahankan default-nya:
  `t.string('type').defaultTo(r'App\Models\User').change()` memperbaiki default yang
  kehilangan backslash-nya.
- **Hitung lewat `DB.table('posts')` bila `updated_at` harus tetap**
  (`git grep -nE "\.(increment|decrement)\(" -- '*.dart'`).
  `Post.query().increment('views')` dan `decrement` memperbarui `updated_at` baris-barisnya,
  seperti di Laravel, dan dengan itu juga daftar yang diurutkan menurut kolom itu, kunci
  cache, atau ETag. `DB.table` tidak mengenal scope milik model: tulis sendiri kondisinya.
  Guard di `bulkWriteGuards` melihat `updated_at` di antara `values`. Beri
  `timestamps: false` pada model yang tabelnya tidak punya kolom itu.
- **Buat baris dengan `create({...})`, bukan dengan `update({...})` pada model baru**
  (`git grep -nE "newInstance\(|ModelNotFoundException" -- '*.dart'`). `update()` dan
  `updateQuietly()` pada model yang belum pernah disimpan atau sudah dihapus tidak menulis
  apa pun dan menghasilkan `false`; dulu barisnya ditambahkan. `refresh()` pada model
  seperti itu mengembalikannya apa adanya, dulu melempar `ModelNotFoundException`: periksa
  `model.exists`.
- **`forceDelete()` juga memicu `deleting` dan `deleted`**, di antara `forceDeleting` dan
  `forceDeleted`, seperti di Laravel (`git grep -nE "forceDelet(ing|ed|e\()" -- '*.dart'`).
  Observer yang mengerjakan hal yang sama di keduanya kini mengerjakannya dua kali: simpan
  di `deleting` saja, atau periksa `model.isForceDeleting` di sana. Observer untuk model
  tanpa soft delete hanya mendengar `deleting` dan `deleted`, jadi pindahkan ke sana apa
  yang mendengarkan dua event lainnya. `deleted` yang menyimpan model menulis barisnya
  lagi: periksa `model.exists` dulu.
- **Upgrade `daravel_activitylog` dan `daravel_medialibrary` bersama `daravel`.** Di samping
  1.35, `daravel_activitylog` versi 1.34 mencatat dua activity `deleted` untuk satu
  `forceDelete()`, dan `daravel_medialibrary` versi 1.34 menghapus media sebelum observer
  `deleting` sempat membatalkannya. Di daftar `observers`, tulis observer yang `deleting`-nya
  bisa membatalkan sebelum `MediaObserver` (`git grep -n "MediaObserver" -- '*.dart'`): bila
  ditanya sesudahnya, barisnya tetap ada tetapi medianya sudah hilang.
- **`sync`, `syncWithoutDetaching`, dan `toggle` menganggap teks `'1'` sebagai id 1**
  (`git grep -nE "\.(sync|syncWithoutDetaching|toggle)\(" -- '*.dart'`), seperti di Laravel.
  `toggle(['1'])` melepas baris yang ada, dan `sync(['1'])` membiarkannya; dulu ditulis baris
  kedua, atau baris baru sebagai gantinya. `attached` kini berisi angka.
- **`created_at` dan `updated_at` milik pivot menjadi tanggal ISO-8601 di JSON**,
  `2026-01-02T03:04:05.000000Z`; dulu teks kolomnya (`git grep -niw "pivot"`, di klien).
  `model.pivot` di Dart tetap seperti semula. Nilai yang Anda berikan ke `attach()` ditulis
  apa adanya; dulu relasi dengan `withTimestamps` menulis waktu pemanggilannya.
- **`ResourceWrapping.wrap('items')` juga menamai baris-baris sebuah halaman**
  (`git grep -n "ResourceWrapping" -- '*.dart'`): `{items, links, meta}`, seperti di Laravel.
  Dulu tetap di bawah `data`, jadi buat klien membacanya di kunci yang baru, dan tulis ulang
  klien Flutter dengan `dartisan client:flutter`.
- **Setelah `ResourceWrapping.disable()`, baca resource dengan data `additional` atau
  `withMeta` di bawah `data`** (`git grep -nE "additional\(|withMeta\(" -- '*.dart'`).
  Jawabannya `{"data": {"id": 1}, "version": 1}`, seperti di Laravel; dulu
  `{"id": 1, "version": 1}`. Untuk dokumen OpenAPI, beri route seperti itu schema seluruh
  body-nya, dengan `shape: .raw`.
- **Taruh entri resource sebelum merge yang berisi kunci yang sama**
  (`git grep -nE "merge(When)?\(|whenLoaded\(" -- '*.dart'`). Untuk kunci yang muncul dua
  kali, nilai pertama yang dipakai, seperti di Laravel; dulu yang terakhir. Fungsi di
  `whenLoaded` tidak lagi dijalankan untuk relasi termuat yang null: entrinya menjadi null.
- **Dengan wrapper selain `data`, beri tahu dokumen OpenAPI route mana yang tidak
  mengikutinya**: `contentType: 'application/vnd.api+json'` di `returns` untuk
  `JsonApiResource`, `raw: true` untuk paginator tanpa resource
  ([Routing](routing.md#validasi-dan-respons-yang-dideklarasikan)). Sampai itu ditulis,
  dokumennya menyebut wrapper itu juga untuk route tersebut. Terima apa yang kemudian
  dilaporkan `dartisan api:breaking` tentang route dengan `raw: true`, dan tentang route yang
  item-nya punya anggota bernama sama dengan wrapper-nya: yang berubah dokumennya, bukan
  jawabannya.
- **Dokumen OpenAPI memuat nilai `in` dalam tipe field-nya**: `[1, 2]` untuk
  `integer|in:1,2`. Dulu isinya teks `["1", "2"]`. Periksa apa yang membaca dokumen itu,
  misalnya klien yang dibuat dengan alat lain.
- **Klien Flutter yang dibuat ulang bisa punya tipe lain**: `List<int?>` dan `Future<User?>`
  bila metadata mengatakan bahwa isi daftar atau jawabannya boleh `null`, dan `Tag2` untuk
  objek kedua yang berjudul `Tag`. Tangani `null`-nya, atau sebutkan class-nya;
  `dart analyze` menunjukkan tempatnya. Jawaban API-nya tetap sama.
- **Klien itu mengirim boolean di query sebagai `1` atau `0`**, tidak lagi `true` atau
  `false`. Rule `boolean` dan `request.boolean` membaca keduanya. Ubah handler yang
  membandingkan teksnya, `request.query['active'] == 'true'` (pencarian `'true'` di atas
  menemukannya).
- **`daravel_permission`: lihat baris yang memakai alias sebelum deploy**, bila aplikasi punya
  morph map (`git grep -nE "[mM]orphMap\(" -- '*.dart'`) dan berbagi tabel dengan Laravel.
  Role dan permission yang diberikan Laravel dengan alias dulu tidak berpengaruh di Daravel,
  dan kini berlaku. Baris baru memakai alias; yang memakai class tetap berlaku
  ([Permission](permissions.md#berbagi-role-dengan-aplikasi-laravel)).

  ```sql
  SELECT model_type, COUNT(*) FROM model_has_roles GROUP BY model_type;
  SELECT model_type, COUNT(*) FROM model_has_permissions GROUP BY model_type;
  ```
- **`daravel_excel`: karakter kontrol tetap ada di ekspor XLSX**, ditulis seperti cara Excel
  (`_x0001_`); dulu dihilangkan. Impor membaca `_x005F_x0001_` sebagai teks `_x0001_`, sesuai
  maksud Excel. PhpSpreadsheet tidak mengenal `_x005F_`.
- **`CACHE_LIMITER=file`: jendela rate limit yang sedang terbuka dimulai lagi satu kali**, saat
  upgrade. Selama proses lama dan baru berjalan berdampingan, setiap versi menghitung
  sendiri-sendiri.
- **`REVERB_SCALING_ENABLED`: setiap isolate worker membaca anggota presence channel-nya setiap
  30 detik** dan mengirim ke kliennya apa yang terlewat. Atur waktunya dengan
  `REVERB_SCALING_RECONCILE`, atau `0` agar tidak pernah
  ([Broadcasting](broadcasting.md#beberapa-server)).
- **Masuk dulu ke channel sebelum mengirim client event di sana** (`whisper` milik Echo). Klien
  yang belum masuk mendapat `pusher:error` dengan kode `4009`; dulu event-nya dibuang tanpa
  pemberitahuan.
- **`daravel_mcp`: klien yang membaca kode error menemukan `-32022`** untuk
  `MCP-Protocol-Version` yang tidak dikenal server, dengan versi yang dikenal di
  `data.supported`. Dulu `-32000`; statusnya tetap `400`. `GET` atau `DELETE` dengan header
  seperti itu dijawab `405`.
- **Di Linux, `SIGHUP` menghentikan server seperti `SIGTERM`**
  (`git grep -niE "sighup|kill.* -(1|hup)\b"`, di skrip dan unit file). Dulu prosesnya langsung
  berakhir, dan pada server yang menjadi proses 1 di sebuah container sinyal itu tidak
  berpengaruh. Di bawah `nohup` server tetap berjalan, dan dengan `APP_PROCESSES` di atas 1
  sinyal itu tetap berarti swap.
- **Penghentian yang di dalamnya sebuah isolate worker crash berakhir dengan exit code 1**,
  begitu juga bila sebuah proses dari `APP_PROCESSES` berakhir dengan error sendiri. Dulu 0.
  Periksa apa yang membaca exit code itu, misalnya systemd atau skrip deploy.
- **`LOG_CHANNEL`, `LOG_STACK`, dan `Log.channel` mengenal semua nama channel milik Laravel**
  (`git grep -n "Log\.channel(" -- '*.dart'`). Dulu `single` dan yang lainnya melempar
  `ConfigException`. Channel yang Anda daftarkan sendiri dengan nama itu tetap didahulukan.
  Daravel tidak punya `slack`, `papertrail`, atau `syslog`: peringatan saat boot menyebut ke
  mana barisnya pergi ([Konfigurasi](configuration.md)).

### 1.35: nama baru
<!-- sha256:08af513fb772 -->

- **`AdvisingHealthCheck` dan `ReconnectingRelay`** baru di `package:daravel`. Ganti nama milik
  Anda, atau sembunyikan nama dari package di import-nya, bila `dart analyze` melaporkan
  bentrok.
- **`extension` buatan sendiri yang menambahkan apa yang kini dimiliki class-nya tidak dipakai
  lagi**, dan tidak ada yang melaporkannya: `Request.wantsJson`, `Model.isForceDeleting`, atau
  frekuensi scheduler seperti `everyThreeMinutes()`. Hapus milik Anda
  (`git grep -nE "extension (.* )?on (Request|Model|ScheduledTask|HasManyThrough)" -- '*.dart'`).
- **`ChannelState` buatan sendiri dengan relay kini ditanya `members`**
  (`git grep -nE "implements .*(ChannelState|BroadcastRelay)" -- '*.dart'`):
  `{'channels': [...]}`, dijawab per channel dengan
  `{'members': {userId: userInfo}, 'silent': [userId, ...]}`, atau dengan null bila saat itu
  tidak bisa dipastikan. Yang menolaknya disebut satu kali di log, dan kliennya diberi tahu apa
  yang juga diberitahukan sebelumnya. Relay yang koneksinya bisa terputus mengimplementasikan
  `ReconnectingRelay`.

### Kembali ke 1.34
<!-- sha256:5752e500179b -->

Kode Anda kembali bersama package-nya, karena kode yang memakai sesuatu yang baru, misalnya
`model.isForceDeleting` atau `float(precision:)`, tidak bisa dikompilasi dengan 1.34, dan
sebagian dari yang diminta bagian ini berarti lain di sana: `givePermissionTo(3)` kembali
berarti sebuah nama, dan parameter `uuid:4` diabaikan.

- **Di server**, arahkan `current` ke rilis sebelumnya, lalu restart server,
  worker, dan scheduler ([Deployment](deployment.md#vps-dengan-systemd-dan-caddy)).
- **Di project**, kembalikan revisi dari sebelum upgrade beserta `pubspec.yaml` dan
  `pubspec.lock`-nya, lalu jalankan `dart pub get --enforce-lockfile`. Bundle yang dibangun
  dengan 1.35 tidak boleh di-deploy lagi: build ulang.
- **Di `.env`**, hapus nama channel yang tidak dikenal 1.34 dari `LOG_CHANNEL` dan
  `LOG_STACK`: `single`, `stderr`, `errorlog`, `emergency`, `slack`, `papertrail`, `syslog`.
  1.34 tidak bisa start dengan salah satunya.

1.35 tidak membawa migration sendiri, jadi tidak ada yang perlu di-rollback. Server dan worker
dari kedua versi bisa berjalan berdampingan di satu database dan satu Redis selama Anda
berpindah, dan selama Anda kembali; presence channel juga. Ketahui apa yang tidak mereka bagi:

- **`daravel_permission` dengan morph map.** 1.34 tidak melihat role dan permission yang disimpan
  1.35 dengan alias, dan juga tidak mencabutnya. Beri dan cabut hanya setelah semua proses
  menjalankan versi yang sama. Setelah kembali, dan bila tidak ada aplikasi Laravel yang berbagi
  tabelnya, isi class di baris-baris itu, juga di `model_has_permissions`:

  ```sql
  UPDATE model_has_roles SET model_type = 'App\\Models\\User' WHERE model_type = 'user';
  ```

  Itu untuk MySQL dan MariaDB; di PostgreSQL dan SQLite tulis setiap backslash satu kali.
- **`CACHE_LIMITER=file`.** Setiap versi menghitung percobaan sendiri-sendiri, jadi sebuah batas
  bisa meloloskan dua kali lipat, dan hitungannya dimulai lagi satu kali saat Anda kembali.
- **Tabel yang dibuat 1.35 di MariaDB dengan `uuid()`** mempertahankan kolom `UUID`-nya. 1.34
  membuat `CHAR(36)` untuk `foreignUuid()`, yang tidak bisa dihubungkan MariaDB ke kolom itu:
  jangan jalankan migration seperti itu dengan 1.34.
- **Angka di MySQL dan MariaDB.** `TINYINT(1)` yang berisi 2 kembali menjadi 1 di jawaban 1.34,
  dan `BIT` menjadi daftar byte.
- **Mail di antrean dengan gambar dari `embed()`.** Worker 1.34 mengirim gambarnya sebagai
  lampiran, dan pesannya tidak menampilkannya. Pindahkan worker lebih dulu, dan kembalikan
  paling akhir.

## Upgrade ke 1.34
<!-- sha256:c3a6d11462e5 -->

Bagian ini untuk aplikasi yang berjalan di Daravel 1.33.x, baik yang berhenti di 1.34
maupun yang lanjut ke versi sesudahnya. Semua perubahan yang tidak kompatibel di 1.34
disebutkan di sini. Setiap butir diawali dengan apa yang harus dikerjakan, dan berlaku
untuk Anda hanya bila Anda memakai apa yang disebutnya. 1.34 mensyaratkan Dart 3.14 atau
lebih baru, sama seperti 1.33. Aplikasi yang masih di 1.32 mengerjakan
[Upgrade ke 1.33](#upgrade-ke-133) di bawah lebih dulu.

Langkah-langkahnya sama dengan [yang di atas](#langkah-langkahnya). Untuk berhenti di
1.34, tulis sendiri `">=1.34.0 <1.35.0"` untuk semua package Daravel, lalu jalankan
`dart pub upgrade`: `^1.34.0` juga mengambil versi sesudahnya. 1.34 tidak membawa
migration sendiri, dan tidak ada pengaturan yang harus diubah.

Periksa satu hal lebih dulu: **body `DB.transaction` yang mengakhiri transaksinya
sendiri**, dengan `ROLLBACK` atau `COMMIT` sebagai SQL
([di bawah](#yang-berubah-di-134)). `dartisan upgrade` menyebutkan file yang berisi
SQL seperti itu.

### Yang berubah di 1.34
<!-- sha256:5d2284d83dd7 -->

- **Batalkan transaksi dengan throw di body-nya, bukan dengan `ROLLBACK` sebagai
  SQL.** Body `DB.transaction` yang mengirim `ROLLBACK` atau `ABORT`, juga di dalam
  skrip atau sebagai `ROLLBACK AND CHAIN`, lalu selesai tanpa error, dulu
  dilaporkan berhasil, dan callback `DB.afterCommit`-nya, termasuk job di queue,
  berjalan untuk pekerjaan yang tidak ada di database. Kini hasilnya `StateError`
  yang menyebut statement-nya, dan callback `DB.afterRollback` berjalan. Akhir yang
  terakhir yang menentukan: `COMMIT` sesudahnya berarti berhasil, `ROLLBACK` setelah
  `COMMIT` tidak. Agar pemanggil tidak melihat error, lempar exception buatan
  sendiri dan tangkap di luar `DB.transaction`
  ([Database](database.md#mengakhiri-transaksi-dengan-sql)). Di SQLite, sebagian besar
  body seperti itu dulu pun mendapat error, "cannot commit - no transaction is active".

  `dartisan upgrade` menyebutkan file-filenya. Untuk menemukan barisnya, juga yang
  berhuruf kecil dan yang ada di skrip beberapa baris:

  ```bash
  git grep -niwE "rollback|abort|commit" -- '*.dart' '*.sql'
  git grep -niE '(\([^a-z]|; *)end(;|[^(a-z][,)]|$| (transaction|work|and))|^ *end *;' -- '*.dart' '*.sql'
  git grep -niE '(\(.|^ *|; *)execute ([a-z0-9_]+([^a-z0-9_ (]|$| using)|immediate)' -- '*.dart' '*.sql'
  ```

  Sebagian besar hasil pencarian pertama adalah komentar dan nama. Yang kedua
  menemukan `END`, kata lain untuk `COMMIT` di PostgreSQL dan SQLite, dan ikut
  menampilkan akhir sebuah trigger atau function. Yang ketiga menemukan prepared
  statement di MySQL dan MariaDB; tidak ada yang bisa memastikan bagaimana statement
  itu mengakhiri transaksinya. Periksa juga SQL di package Anda, dan setiap `catch`
  yang mengirim `ROLLBACK` lalu melempar error supaya `attempts:` mencoba lagi: body
  seperti itu tidak diulang.
- **Baris yang ditulis setelah `ROLLBACK AND CHAIN` atau `ROLLBACK; BEGIN` tidak lagi
  tersimpan** bila body membiarkan transaksi kedua itu terbuka lalu selesai. Di 1.33
  transaksi itu di-commit; kini dibatalkan bersama `StateError`-nya. Kerjakan bagian
  itu di `DB.transaction` tersendiri, setelah yang pertama.
- **`StateError` itu tidak berarti bahwa tidak ada yang tersimpan**, begitu juga
  callback `DB.afterRollback`. Hasil `COMMIT` sebelumnya, yang dikerjakan skrip
  setelah `ROLLBACK`-nya tanpa `BEGIN`, dan penulisan di koneksi lain tetap ada.
  Jangan langsung mengulang pekerjaannya, dan periksa callback yang membatalkan
  sesuatu di luar database.
- **`DB_PGSQL_CLIENT=package` dan SQLite: jangan menulis apa pun setelah `COMMIT`
  atau `ROLLBACK` sebagai SQL di body yang sama.** Penulisan itu langsung tersimpan
  sendiri, seperti di 1.33: body yang mengirim `ROLLBACK`, menambah satu baris, lalu
  selesai mendapat `StateError`, padahal barisnya ada di database. Client PostgreSQL
  milik Daravel dan driver untuk MySQL dan MariaDB menolak penulisan seperti itu.
- **MySQL dan MariaDB: panggil procedure yang meng-commit di luar `DB.transaction`**
  (`git grep -niw "call" -- '*.dart' '*.sql'`). Bila procedure itu mengakhiri
  transaksinya, tidak ada yang tahu apakah dengan `COMMIT` atau `ROLLBACK`, dan
  hasilnya `StateError` yang sama; dulu dilaporkan berhasil.
- **PostgreSQL: `COMMIT` sebagai SQL setelah statement yang gagal** juga menjadi error
  itu bila skripnya berlanjut, sebagai `COMMIT AND CHAIN` atau `COMMIT; BEGIN`. Server
  menjawabnya dengan `ROLLBACK`; dulu dilaporkan berhasil.
- **SQLite: body yang diakhiri `COMMIT` sebagai SQL dilaporkan berhasil.** Dulu
  barisnya juga tersimpan, tetapi pemanggil mendapat "cannot commit - no transaction
  is active". Setelah `COMMIT; BEGIN`, `attempts:` tidak lagi mengulang body itu.
- **PostgreSQL di belakang PgBouncer: pembacaan yang diputus PgBouncer kini menjadi
  `503`** (`DatabaseUnreachableException`), bukan lagi `500`, begitu juga transaksi.
  Penulisan di luar transaksi yang terputus melempar `UnknownWriteException`:
  penulisan itu mungkin sudah terjadi, jadi periksa datanya sebelum mengulanginya
  ([Database](database.md#saat-server-database-mati)).
- **PostgreSQL: `DB.transaction` di dalam `DB.transaction` lain gagal bila
  savepoint-nya sudah tidak ada**, setelah `COMMIT AND CHAIN`, `ROLLBACK AND CHAIN`,
  atau `ROLLBACK TO` maupun `RELEASE` ke savepoint yang Anda buat sebelumnya. Hanya
  1.33.0 yang melaporkannya berhasil: di 1.32, sejak 1.33.1, dan dengan
  `DB_PGSQL_CLIENT=package`, itu adalah error.
- **PostgreSQL: query di dalam trigger bisa berjalan dengan rencana lain.** Bila
  dipicu oleh penulisan biasa di luar transaksi (`INSERT` berisi nilai, `UPDATE` atau
  `DELETE` dengan primary key), query itu berjalan dengan `plan_cache_mode = auto`,
  yaitu default PostgreSQL, bukan lagi dengan `force_custom_plan` seperti di 1.33.
  Setelah lima kali berjalan, server boleh menyimpan satu rencana untuk semua nilai,
  dan itu bisa lambat bila beberapa nilai jauh lebih sering muncul daripada yang
  lain. Berikan pengaturannya pada fungsi seperti itu:

  ```sql
  ALTER FUNCTION my_trigger() SET plan_cache_mode = force_custom_plan;
  ```

  Fungsi yang membaca pengaturan itu lalu mengembalikannya dengan
  `set_config(..., false)` membuat session tetap pada `auto`: pakai klausa di atas
  atau `SET LOCAL`. Log server dan `pg_stat_statements` kini menampilkan `set_config`
  di depan setiap penulisan seperti itu. Tidak ada yang berubah dengan
  `DB_STATEMENT_CACHE_SIZE=0` atau `DB_PGSQL_CLIENT=package`
  ([Database](database.md#apa-yang-disimpan-koneksi)).
- **Driver database buatan sendiri: nama baru** di
  `package:daravel/database_driver.dart` adalah `BodyEnd`, `BodyEnds`, `SeenEnds`, dan
  `SavepointExecutor`. Ganti nama milik Anda, atau sembunyikan di import-nya
  (`hide BodyEnd`), bila `dart analyze` melaporkan bentrokan.
- **Class milik Anda yang bernama `StopCensus` atau `ServerTransportCounted`**
  bentrok dengan class baru Daravel. Di tempat yang dilaporkan `dart analyze`,
  sembunyikan milik Daravel di import-nya:
  `import 'package:daravel/daravel.dart' hide StopCensus;` (begitu juga
  `package:daravel/http.dart`).
- **`LOG_STACK=daily` dengan beberapa isolate atau proses: ganti setiap proses 1.33
  yang menulis ke `storage/logs` yang sama.** Mulai 1.34 para penulis sebuah file
  bergantian, dan baris yang dulu saling menimpa, lebih dari sepertiga pada laju
  tinggi, kini tersimpan. Proses 1.33 tidak ikut bergantian: selama masih ada yang
  berjalan di sampingnya, seperti pada rolling deployment dengan `storage/` bersama
  atau `queue:work` yang terlupa, baris dari kedua versi hilang. Jadi file itu, dan
  apa pun yang menghitung barisnya, membesar setelah upgrade walaupun log-nya tidak
  bertambah: periksa disk dan alert atas jumlah baris. File yang dipindahkan
  `logrotate` dibuat lagi dalam satu detik, jadi `copytruncate` atau restart
  sesudahnya tidak perlu.
- **Setiap kali berhenti, server menulis satu baris log lagi** tentang nasib setiap
  koneksi: `warning` bila ada request yang hilang atau mungkin hilang, selain itu
  `info`. Periksa alert Anda bila alert itu menghitung warning saat deploy
  ([Deployment](deployment.md#nasib-setiap-koneksi)).

### Kembali ke 1.33
<!-- sha256:019b0a70523d -->

Apa yang diminta bagian ini juga berjalan di 1.33, jadi kode itu boleh tetap ada.

- **Di server**, arahkan `current` ke rilis sebelumnya, lalu restart server,
  worker, dan scheduler ([Deployment](deployment.md#vps-dengan-systemd-dan-caddy)).
- **Di project**, kembalikan `pubspec.yaml` dan `pubspec.lock` dari sebelum upgrade,
  lalu jalankan `dart pub get --enforce-lockfile`. Bundle yang dibangun dengan 1.34
  tidak boleh di-deploy lagi: build ulang.

1.34 tidak membawa migration sendiri, jadi tidak ada yang perlu di-rollback. Server dan
worker dari kedua versi bisa berjalan berdampingan di satu database dan satu Redis
selama Anda berpindah, dan selama Anda kembali; hanya baris di file log harian yang
dipakai bersama yang hilang sementara itu.

## Upgrade ke 1.33
<!-- sha256:b004c360950d -->

Bagian ini untuk aplikasi yang berjalan di Daravel 1.32.x, baik yang berhenti di 1.33
maupun yang lanjut ke versi sesudahnya. Semua perubahan yang tidak kompatibel di 1.33
disebutkan di sini. Setiap butir diawali dengan apa yang harus dikerjakan, dan berlaku untuk Anda
hanya bila Anda memakai apa yang disebutnya. 1.33 mensyaratkan Dart 3.14 atau lebih
baru, sama seperti 1.32. Aplikasi yang masih di 1.31 mengerjakan
[Upgrade ke 1.32](#upgrade-ke-132) di bawah lebih dulu.

Langkah-langkahnya sama dengan [yang di atas](#langkah-langkahnya). Untuk berhenti di
1.33, tulis sendiri `">=1.33.0 <1.34.0"` untuk semua package Daravel, lalu jalankan
`dart pub upgrade`: `^1.33.0` juga mengambil versi sesudahnya. 1.33 tidak membawa migration sendiri.

Periksa satu hal lebih dulu, apa pun yang dipakai aplikasi Anda: **singleton yang
mengambil sesuatu milik satu request** kini tidak lagi melakukannya diam-diam
([di bawah](#singleton-tidak-mengambil-apa-pun-milik-satu-request)).
`dartisan doctor` menemukannya.

### 1.33: yang bisa menghentikan start
<!-- sha256:3e274b0ff34c -->

- **S3: isi nilai `AWS_*` untuk disk default yang namanya Anda tentukan sendiri.**
  Dengan `withS3(disk: 'media')` dan `FILESYSTEM_DISK=media`, aplikasi tidak bisa
  boot selama key, secret, atau bucket-nya belum ada, atau `AWS_VISIBILITY` bukan
  `private` maupun `public`. Dulu itu hanya berlaku untuk nama `s3`. Bila bucket-nya
  tidak dipakai, sebutkan `FILESYSTEM_DISK` lain.
- **PostgreSQL tanpa TLS: apakah server meminta password dalam teks biasa?** Itu
  berarti `password` di `pg_hba.conf`, atau `auth_type = plain` di PgBouncer.
  Koneksinya kini gagal sebelum password dikirim, kecuali server berada di alamat
  loopback atau Unix socket. Aktifkan TLS (`DB_SSLMODE=require` atau
  `verify-full`), atau terima keadaan itu dengan `DB_REQUIRE_AUTH=password`
  ([Database](database.md#cara-postgresql-boleh-meminta-password)). SCRAM dan md5
  tetap seperti semula.
- **MySQL dan MariaDB: cari `DB_SOCKET` di `.env`.** Yang berasal dari Laravel dulu
  diabaikan; kini nilainya mengalahkan `DB_HOST`, juga host di `DB_URL`. Kosongkan bila
  ingin tetap memakai TCP.

### 1.33: yang gagal saat berjalan
<!-- sha256:06d90c64fddb -->

- **Daftarkan service yang mengambil sesuatu milik satu request dengan `scoped`**,
  atau biarkan singleton menyimpan container
  ([di bawah](#singleton-tidak-mengambil-apa-pun-milik-satu-request)). Request
  pertama yang meminta singleton itu kini mendapat `ScopeRequiredException`, yaitu
  `500`.
- **Beri `await` pada setiap query di dalam `DB.transaction`** (`dartisan lint`,
  `unawaited_in_db_transaction`). Bila query yang ditinggalkan body-nya gagal,
  transaksi kini di-rollback dan melempar error; dulu sisanya tetap di-commit. Job,
  mail, atau `Cache.add` di database yang ditinggalkan juga termasuk. Agar tetap
  commit tanpa job itu, pasang `catchError` atau `ignore()` pada `Queue.dispatch`.
  Untuk melanjutkan sesudah query yang mungkin gagal, beri `await` dan tangkap
  errornya di dalam body ([Database](database.md#query)).
- **Database yang mati menghasilkan `503` dengan `Retry-After`, tidak lagi `500`.** Buat
  alert untuk `500` juga menghitung `503`, atau pantau `/up/ready`. Klien boleh
  mengulang request seperti itu: taruh semua penulisannya di satu transaksi, atau
  jadikan route-nya `.idempotent()`. Penulisan yang mungkin sudah terjadi tetap `500`
  ([Database](database.md#saat-server-database-mati)).
- **Tangkap `DatabaseUnreachableException`, bukan error dari driver**
  (`git grep -nE "on (SocketException|ServerException|MySQLClientException)"`), di
  sekitar `DB.connection()`, query pertama sebuah proses, atau awal transaksi. Error
  dari driver ada di `previous`-nya. `on QueryException` juga menangkapnya.
- **Apakah halaman error Anda menentukan status dari jenis errornya?** Ambil status dan
  header-nya dari `e.statusOf(error, request)`
  ([Halaman error buatan sendiri](responses.md#halaman-error-buatan-sendiri)).
- **`POST` yang session-nya tidak bisa disimpan menghasilkan `500` tanpa
  `Retry-After`, juga dengan session di Redis atau cache store.** Dulu `503`, dan
  klien yang mengulangnya menulis dua kali apa yang sudah disimpan route. `GET`
  tetap `503` ([Session](sessions.md#saat-penyimpanannya-mati)).
- **Baca body sebelum request dijawab** (`git grep -n "terminate("`). Handler yang
  melewati timeout atau `terminate()` yang baru pertama kali membacanya mendapat
  `StateError`; dulu body-nya kosong
  ([Operasional](operations.md#request-yang-melewati-timeout)).
- **Akhiri transaksi dengan return atau throw, bukan dengan `COMMIT` atau `ROLLBACK`
  sebagai SQL** (`git grep -nE "'(COMMIT|ROLLBACK)"`). Di PostgreSQL, statement
  berikutnya di body itu gagal, begitu juga transaksinya. Migration tetap berjalan
  seperti semula. Di PostgreSQL, MySQL, dan MariaDB, `attempts:` tidak lagi
  mengulang body seperti itu, juga tidak karena deadlock sesudah `ROLLBACK`.
- **MySQL dan MariaDB: jangan kirim apa pun ke executor dari `transaction` milik driver
  sesudah body-nya selesai**, misalnya dari timer. Kini itu menjadi
  `MySQLClientException`; dulu statement seperti itu berjalan di luar transaksi. Kirim
  ke driver-nya, atau beri `await` di dalam body. `DB.transaction` sudah menolaknya
  sejak dulu.
- **`chunkById`: ikutkan kolomnya di select** (`git grep -n "chunkById("`), atau
  sebutkan namanya dengan `alias:`. Tanpa itu, pemanggilannya menjadi `StateError`
  sesudah halaman pertama, juga bila hanya ada satu halaman.
- **Redis: kirim `MULTI` … `EXEC` sebagai satu `pipeline`**
  (`git grep -nE "'(MULTI|EXEC|DISCARD|WATCH|UNWATCH|SELECT)'"`). `Redis.command`
  menolak masing-masing dengan `UnsupportedError`, karena semua pemanggil di satu
  isolate berbagi koneksi itu. Untuk membaca di antara `WATCH` dan `MULTI`, buka
  koneksi dengan `Redis.connection().dedicated()` dan tutup sesudahnya; di Redis
  Cluster pakai `dedicated(key: ...)`. Pilih database dengan `REDIS_DB`.
- **Redis: `SUBSCRIBE`, `MONITOR`, `AUTH`, `QUIT`, dan sejenisnya juga ditolak**, di
  `command()` dan di `pipeline()`. Pakai `Redis.subscribe`, user dan password di
  konfigurasi, dan `close()`.
- **Beri `await` pada apa yang dibutuhkan pipeline Redis berisi `MULTI` atau perintah
  yang memblokir.** Pipeline itu berjalan di samping perintah lain, tidak lagi
  sesudahnya, di koneksinya sendiri. Paling banyak delapan pipeline dengan `MULTI`,
  `WATCH`, atau `SELECT` berjalan bersamaan di satu isolate; yang menunggu giliran
  lebih lama dari `REDIS_COMMAND_TIMEOUT` gagal, dan tidak ada isinya yang terkirim.
- **Jawab dengan status mulai dari 200** (`git grep -nE "status: 1[0-9]{2}\b"`).
  Handler yang menjawab dengan status di bawahnya, misalnya `103`, menghasilkan
  `500`.
- **JWT dari penerbit lain: apakah `sub` berupa teks atau bilangan bulat?** Guard JWT
  menolak token yang `sub`-nya selain itu, termasuk `7.0` dan bilangan bulat yang
  melebihi 64 bit. Bila Anda memakai codec-nya, `JwtClaims.subject` menjadi `null`:
  periksa sebelum dipakai di query.
- **SQLite: sebutkan key dari tabel yang key-nya bukan `id`**
  (`git grep -n "insertGetId("`), dengan `idColumn:`. `insertGetId` mengembalikan isi
  kolom itu di barisnya, tidak lagi nomor barisnya. Tabel tanpa kolom itu dan tanpa
  `INTEGER PRIMARY KEY` menolak insert-nya: pakai `insert`.
- **Job yang middleware-nya menunggu membutuhkan `timeout` lebih panjang**: waktu
  middleware ikut dihitung, seperti di Laravel.
- **Penulisan ke cache `process` yang berakhir dengan `CoordinatorTimeoutException`
  tidak dikerjakan.** Dulu masih bisa dikerjakan belakangan. Coba lagi bila nilainya
  penting.
- **`dartisan mcp:app` mematuhi `MCP_MAX_BODY`, `MCP_MAX_BATCH`, dan
  `MCP_MAX_JSON_DEPTH`.** Naikkan nilainya untuk klien yang mendapat error `-32600`.
- **Di test, `assertRedirect('/login')` gagal bila tidak ada header `Location`.**
  `assertRedirect()` hanya memeriksa statusnya.

### 1.33: yang memberi hasil lain, tanpa error
<!-- sha256:7ea23ca0083d -->

- **Job, broadcast, dan `DB.afterCommit` juga menunggu transaksi di koneksi
  bernama** (`git grep -n "connection: '"`), dan rollback membatalkannya.
  `Queue.dispatch` yang ditunggu di dalamnya menghasilkan `null`, bukan id job. Agar
  langsung dikirim, pakai `Queue.dispatch(job).beforeCommit()`, atau
  `afterCommit: false` untuk broadcast.
- **Transaksi di koneksi lain di dalam `DB.transaction` tidak lagi menutupi transaksi
  luarnya** ([di bawah](#transaksi-di-dalam-transaksi-di-koneksi-lain)).
- **Tabel di koneksi tersendiri: pindahkan.** Hanya bila
  `ACTIVITY_LOGGER_DB_CONNECTION`, `HORIZON_STORE_CONNECTION`,
  `SESSION_CONNECTION`, atau `REVERB_SCALING_CONNECTION` menyebut koneksi selain
  default ([di bawah](#tabel-di-koneksi-tersendiri)).
- **PostgreSQL: `now()` di dalam transaksi adalah waktu statement pertamanya**, bukan
  waktu `DB.transaction` dipanggil, karena `BEGIN` dikirim bersama statement itu. Baca
  waktunya lebih dulu bila waktu mulai itu penting.
- **PostgreSQL: isi `DB_STATEMENT_CACHE_SIZE=0` selama Anda mengubah tipe kolom** pada
  aplikasi yang sedang berjalan. Tanpa itu, setiap isolate bisa menggagalkan satu
  transaksi yang membaca kolom itu, karena koneksinya menyimpan statement yang
  dibuat untuk tipe lama. Bila kolomnya menjadi lebih sempit atau mendapat jenis tipe
  lain, kondisi pada kolom itu juga bisa menemukan baris yang berbeda, tanpa error,
  sampai satu menit setelah perubahan, dan di 1.33 sampai aplikasi dijalankan ulang
  ([rinciannya](database.md#apa-yang-disimpan-koneksi)).
- **Daftarkan `DB.listen` sebelum query pertama.** Query di koneksi yang terbuka
  dikirim sebelum pemanggilannya kembali, jadi listener yang ditambahkan tepat
  sesudahnya tidak mendengarnya.
- **`required_if` dan `required_unless` membaca teks `'false'` di field `boolean`
  sebagai false** (`git grep -nE "required_(if|unless):[^']*(true|false)"`). Dulu
  `flag=false` dari form berlaku sebaliknya: kembalikan nilai yang Anda tukar karena
  itu.
- **`contains` membandingkan seperti `in_array` di PHP, dan `doesnt_contain`
  membandingkan sebagai teks**
  (`git grep -nE "contain(s|):|Rules\.(contains|doesntContain)"`). `contains:1`
  menerima `[true]`; untuk daftar boolean, tulis `contains:0` untuk false.
  `doesnt_contain:1` kini menolak `[1]` dan `[true]`.
- **Google Calendar: beri `list` periode atau `max:`**
  (`git grep -nE "alendar.*\.list\("`). Pemanggilan itu mengembalikan semua event,
  tidak lagi paling banyak 250. `from: DateTime.now()` kini berarti waktu jam dinding
  itu di `APP_TIMEZONE`: kirim `Clock.nowUtc()`.
- **Activity log di PostgreSQL: kolom JSON di `useAttributeRawValues` dicatat sebagai
  teks.** Kode yang membaca catatan lama dan baru men-decode nilainya bila berupa
  string.
- **Load shedding menolak lebih cepat saat ada lonjakan besar.** Dengan
  `HTTP_MAX_QUEUE_DELAY` (500 ms di produksi), antrean yang terus memanjang mendapat
  `503` dalam satu detik, juga dengan `HTTP_MAX_CONCURRENCY=auto`, dan database yang
  berhenti menjawab menghasilkan `503` sebelum `DB_CONNECT_TIMEOUT`. Periksa alert
  yang menghitungnya.
- **Koneksi antrean dengan nama sendiri disebut dengan nama itu** di
  `JobContext.connection`, di event antrean, dan di `failed_jobs`. Ini berlaku untuk
  Anda hanya bila memakai `withQueueDriver('tenant_b', ...)` buatan sendiri. Baris yang
  ditulis 1.32 menyebut driver-nya di sana (`redis`, `database`), dan `queue:retry`
  memasukkan job-nya ke koneksi dengan nama itu. Isi dulu nama yang benar di baris
  tersebut: `update failed_jobs set connection = 'tenant_b' where uuid = '...'`.
- **`SESSION_DRIVER=file` atau cache store `file`: jalankan semua proses aplikasi
  sebagai satu user**, termasuk perintah yang Anda ketik di server. Di Linux dan macOS,
  session kini juga disimpan dan diakhiri dengan lock file, yaitu
  `.daravel-remove.lock` di direktori session (`mutex/forget.lock` di direktori cache).
  Bila file itu dibuat user lain, server mencatat peringatan yang menyebut file-nya,
  dan setiap isolate hanya menunggu dirinya sendiri. Serahkan file itu
  ke user yang menjalankan server, atau hapus.
- **`DARAVEL_ENGINE=native`: query baca yang pendek berbagi koneksi bila pool sudah
  terpakai semua.** Isi `DB_PGSQL_SHARED_READS=0` atau `DB_MYSQL_SHARED_READS=0` bila
  view, operator, atau cast di query Anda memanggil function buatan sendiri yang
  menulis, mengambil lock, atau mengubah pengaturan
  ([Database](database.md#query-baca-pendek-yang-berbagi-koneksi)).
- **`DARAVEL_ENGINE=native` berjalan di core milik Daravel sendiri bila build-nya
  punya library itu**, tidak lagi di `relic_native`. Build mengambil library tersebut
  bila sudah dirilis untuk platformnya, juga untuk server yang memakai `dart:io`, dan
  mencoba sampai lima detik bila tidak ada akses ke luar. `HTTP_NATIVE_BACKEND=relic`
  mengembalikannya tanpa build baru; `core: false` di bawah
  `hooks: user_defines: daravel_native:` di `pubspec.yaml` tidak mengambil apa pun. Di
  core ini:
  - `HTTP_NATIVE_MAX_CONNECTIONS` dihitung per isolate, tidak lagi untuk seluruh
    proses: bagi nilainya dengan `APP_ISOLATES`;
  - body request yang chunked dilayani, juga dengan
    `HTTP_NATIVE_CHUNKED_BODIES=false`, dan yang memakai trailer mendapat `400`;
  - request yang target-nya URL utuh dengan host yang bukan `Host` mendapat `400`;
  - klien yang tidak mengambil apa pun dari jawabannya selama 60 detik diputus
    (`HTTP_NATIVE_SEND_TIMEOUT`);
  - body sampai ke route saat masih dikirim, jadi upload yang lambat ikut dihitung di
    `HTTP_MAX_IN_FLIGHT`;
  - WebSocket berjalan, dan worker yang hilang diganti sendirian.

  Daftar lengkapnya ada di
  [Core milik Daravel sendiri](deployment.md#core-milik-daravel-sendiri).

### 1.33: nama baru
<!-- sha256:e27f5c1bc97d -->

Ganti nama milik Anda, atau sembunyikan nama dari package di import-nya, bila
`dart analyze` melaporkan bentrok:

- `package:daravel`: `ClientSockets`, `DatabaseUnreachableException`,
  `TransactionEffect`, `UnknownWriteException`, `UnreachableErrors`,
  `JobStillQueuedException`, `JsonCell`,
  `JsonCellForm`, `JsonCells`, `MissingTableErrors`, `PoolWaitTeller`,
  `PostgresClient`, `RawSocketOpener`, `ReplacingFailedJobProvider`,
  `ReservationQueueDriver`, `ReservationReclaimableQueueDriver`,
  `ReservationState`, `ServerTransportUpgradable`, dan `UnknownCommitException`
- `package:daravel_native`: `nativeTransport`
- `package:daravel_session`: `RenewingSessionHandler`

### Singleton tidak mengambil apa pun milik satu request
<!-- sha256:d28cb0a62c0c -->

Singleton dibuat satu kali di setiap isolate, oleh request pertama yang
membutuhkannya. Bila factory-nya mengambil tenant, user, atau session, semua request
berikutnya mendapat milik request pertama itu. Kini container menolaknya.
`dartisan doctor` membuat setiap singleton di dalam request tersendiri, lalu
menyebutkan mana yang melakukannya dan di mana:

```text
[FAIL] Singleton Reports takes what belongs to one request
         The singleton [Reports] asked for [Tenant] while it was being built (Reports -> Tenant). …
         In bootstrap/app.dart:24.
```

Ada tiga jalan keluar:

```dart
c.singleton((c) => Reports(c.make<Tenant>())); // refused

c.scoped((c) => Reports(c.make<Tenant>()));    // one for each request
c.singleton((c) => Reports(c));                // asks c.make<Tenant>() in its methods
c.singleton((c) => Reports(c.make<Tenant>()), keepsScoped: true); // as it was
```

- **`scoped`** cocok untuk kebanyakan service. Apa pun yang mengambilnya juga harus
  `scoped`, atau menyimpan container.
- **Simpan container** bila service-nya mahal dibuat atau menyimpan state untuk semua
  request. Panggil `c.make<Tenant>()` di dalam method, bukan di constructor.
- **`keepsScoped: true`** hanya bila nilainya sama untuk setiap request.

`doctor` tidak menjalankan middleware, jadi ada dua jenis yang tidak bisa
disebutkannya. Baca sendiri (`git grep -nE "singleton[(<]"`): factory yang mengambil
session, user, locale, atau nilai `Context` hanya bila ada, dan factory `async` yang
membaca `Request.current` sesudah `await`, yang di sana bernilai `null`. Singleton
yang tidak bisa dibuatnya menjadi catatan, beserta alasannya.

Apa yang dimulai factory dan dibiarkan berjalan, seperti timer atau loop, tidak punya
request lagi. `Context.add`, `Log.withContext`, dan `setCurrentLocale` melempar
`StateError` di sana: panggil di dalam request. Test untuk project Anda sendiri:

```dart
final failed = await app.buildSingletons();
expect(failed.values.whereType<ScopeRequiredException>(), isEmpty);
```

### Transaksi di dalam transaksi di koneksi lain
<!-- sha256:d45d09d4318c -->

Berlaku untuk Anda hanya bila `DB.transaction(..., connection: 'legacy')` berjalan di
dalam `DB.transaction` di koneksi default, atau sebaliknya.

- Query dari body dalam ke koneksi luar kini menjadi bagian dari transaksi luar,
  seperti di Laravel, beserta model, cache `database`, lock-nya, dan antrean
  `database`. Dulu semuanya berada di luar transaksi itu dan tetap ada sesudah
  rollback-nya. Tulis baris yang harus tetap ada, misalnya baris audit, sesudah
  transaksi luar, atau di koneksi tersendiri.
- `DB.inTransaction` dan `DB.transactionLevel()` ikut menghitung transaksi luar di
  sana.
- Beri transaksi dalam `attempts:` sendiri. `attempts:` milik transaksi luar tidak
  lagi mengulang body-nya karena deadlock di koneksi lain.
- Bila sebuah body sudah ditinggalkan, karena `timeout:`-nya lewat atau dibatalkan,
  setiap query yang masih dikirimnya gagal, di koneksi mana pun. Tulis baris log
  sesudah `DB.transaction` melempar error.
- Isi `QUEUE_UNIQUE_LOCK_STORE=redis` untuk unique job di antrean di luar database:
  lock di database ikut hilang bersama rollback transaksi luar, padahal job-nya sudah
  masuk antrean.

### Tabel di koneksi tersendiri
<!-- sha256:2e5d22c92030 -->

Migration dari setiap fitur ini kini membuat tabelnya di koneksi yang diatur untuk
fitur itu. Dulu tabelnya dibuat di koneksi default, tempat fitur itu tidak mencarinya.
Aplikasi yang sudah menjalankan migration-nya tetap menyimpan tabelnya di sana, dan
`migrate` tidak memindahkannya. Bila tabel di koneksi yang benar sudah Anda buat
sendiri, atau dibuat Laravel, tidak ada yang perlu dikerjakan. Bila belum, hapus baris
migration itu di koneksi default, lalu jalankan `dartisan migrate`:

```sql
delete from migrations where migration = '2026_10_29_000000_create_sessions_table';
```

| Pengaturan | Migration |
| :-- | :-- |
| `ACTIVITY_LOGGER_DB_CONNECTION` | `2026_10_28_000000_create_activity_log_table` |
| `HORIZON_STORE_CONNECTION`, dengan `HORIZON_STORE=database` | `0001_01_01_000010_create_horizon_tables` |
| `SESSION_CONNECTION`, dengan `SESSION_DRIVER=database` | `2026_10_29_000000_create_sessions_table` |
| `REVERB_SCALING_CONNECTION`, dengan driver `database` | `0001_01_01_000003_create_broadcasting_tables` |

Tabel lama di koneksi default tetap ada; hapus bila isinya tidak lagi Anda butuhkan.
`migrate:rollback` dan `migrate:reset` menghapus tabel di koneksi lain hanya bila
kosong, termasuk milik Pulse, dan log menyebutkan statement untuk yang lainnya.

### Kembali ke 1.32
<!-- sha256:853b0b173ddb -->

Kode Anda kembali bersama package-nya, karena kode yang memakai sesuatu yang baru,
seperti `keepsScoped:`, tidak bisa dikompilasi dengan 1.32.

- **Di server**, arahkan `current` ke rilis sebelumnya, lalu restart server,
  worker, dan scheduler ([Deployment](deployment.md#vps-dengan-systemd-dan-caddy)).
- **Di project**, kembalikan revisi sebelum upgrade beserta `pubspec.yaml` dan
  `pubspec.lock`-nya, lalu jalankan `dart pub get --enforce-lockfile`. Bundle yang
  dibangun dengan 1.33 tidak boleh di-deploy lagi: build ulang.

1.33 tidak membawa migration sendiri, jadi tidak ada yang perlu di-rollback.

Selama server dari kedua versi berjalan, seperti pada rolling deploy:

- **Jalankan `queue:retry` dari versi baru.** Milik 1.32 juga memasukkan job yang masih
  dipegang worker, dan dengan Redis job itu bisa hilang.
- **Reverb dengan `REVERB_SCALING_ENABLED`:** keduanya berbagi tabel dan key. Nama di
  `broadcast_servers.server` dan `broadcast_members.server` berakhiran `#<life>` untuk
  server 1.33: query buatan sendiri membandingkan bagian di depan `#`.

## Upgrade ke 1.32
<!-- sha256:ad2419ec644c -->

Bagian ini untuk aplikasi yang berjalan di Daravel 1.31.x, baik yang berhenti
di 1.32 maupun yang lanjut ke versi sesudahnya. Semua perubahan yang tidak
kompatibel di 1.32 disebutkan di sini.
Setiap butir diawali dengan apa yang harus dikerjakan, dan berlaku untuk Anda
hanya bila Anda memakai apa yang disebutnya. Daftar lengkapnya ada di
[changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).
1.32 mensyaratkan Dart 3.14 atau lebih baru, sama seperti 1.31. Aplikasi yang
masih di 1.30 mengerjakan [Upgrade ke 1.31](#upgrade-ke-131) di bawah lebih
dulu, dan yang masih di 1.29 mengerjakan [Upgrade ke 1.30](#upgrade-ke-130)
sebelum itu.

Bila pindah dari 1.29 langsung ke 1.32, periksa ini lebih dulu. Semuanya sampai ke
server tanpa perubahan pada kode atau pengaturannya:

| Periksa | Karena | Sejak |
| :-- | :-- | :-- |
| `APP_ISOLATES` | bila tidak diisi, server menjalankan satu isolate per prosesor, dan semua yang berjalan di proses web berjalan satu kali di masing-masing ([di bawah](#1-app_isolates-dan-cache_store-punya-default-baru)) | 1.30 |
| `TRUSTED_PROXIES` | framework membacanya sendiri ([di bawah](#3-requestip-di-balik-proxy)) | 1.30 |
| Halaman error Anda | halaman itu juga menjawab selama Redis mati ([di bawah](#132-yang-gagal-saat-berjalan)) | 1.31 |
| `APP_KEY` | satu byte berulang menghentikan start ([di bawah](#app_key-berisi-satu-byte-berulang-tidak-bisa-boot)) | 1.32 |
| `DB_SSLROOTCERT` | tanpa `DB_SSLMODE`, artinya kini `verify-full` ([di bawah](#132-yang-bisa-menghentikan-start)) | 1.32 |

Pencariannya memakai `git grep`, yang bekerja sama di semua shell dan
membaca file yang dilacak git. Bila pencarian tidak menemukan apa-apa,
butir itu tidak berlaku untuk Anda, kecuali disebutkan lain.

### 1.32: yang bisa menghentikan start
<!-- sha256:5a412f150eda -->

- **Ganti `APP_KEY` yang berisi satu byte berulang**, seperti
  `base64:AAAA...A=`, di setiap environment
  ([di bawah](#app_key-berisi-satu-byte-berulang-tidak-bisa-boot)).
- **PostgreSQL: periksa `DB_SSLROOTCERT` tanpa `DB_SSLMODE`**, juga
  `?sslrootcert=` tanpa `sslmode` di URL. Artinya kini `verify-full`; dulu
  koneksinya tanpa TLS. Bila gagal, server tidak memakai TLS, atau sertifikatnya
  bukan dari CA itu atau tidak menyebut `DB_HOST`. Perbaiki, atau pertahankan
  keadaan lama dengan `DB_SSLMODE=disable`
  ([Database](database.md#tls-ke-server-database)).
- **MySQL dan MariaDB: cari `MYSQL_ATTR_SSL_CA` di samping `DB_SSLROOTCERT=` yang
  kosong** tanpa `DB_SSLMODE`. CA itu kini berlaku: koneksi memakai TLS dan
  memeriksa sertifikat serta nama host. Untuk server tanpa TLS, hapus variabel itu
  atau isi `DB_SSLMODE=disable`.
- **Bagikan state store cache buatan sendiri**, dengan `APP_PROCESSES` di atas 1
  atau `APP_CLUSTERED=true` (`git grep -nE "withCacheStore|extend\("`). Server
  tidak mau start bila `CACHE_STORE`, `CACHE_LIMITER`, `QUEUE_UNIQUE_LOCK_STORE`,
  atau `idempotent(store:)` menyebut store yang nilai atau lock-nya tidak dibagi
  antarproses. Pakai `database` atau `redis`, atau terima keadaan itu dengan
  `APP_PROCESSES_ALLOW_UNSHARED_STATE=true`. Store yang menulis ke disk juga
  mengimplementasikan `MachineCacheStore`; itu cukup untuk `APP_PROCESSES`, tetapi
  tidak untuk `APP_CLUSTERED`. `dartisan doctor` gagal karenanya sebelum deploy
  ([Beberapa proses](deployment.md#beberapa-proses)).
- **Ganti nama session guard yang memuat titik**, seperti `my.app`
  ([di bawah](#nama-session-guard-tidak-boleh-memuat-titik)).
- **Hapus `.env.encrypted` yang kosong atau hanya berisi komentar**, juga
  `.env.<APP_ENV>.encrypted`. Bila kunci dekripsinya diisi, aplikasi tidak bisa
  boot.
- **Reverb: tulis `rate_limiting` sebagai objek**,
  `{"enabled": true, "max_attempts": 60}`, atau hilangkan. Periksa `REVERB_APPS`
  dan tabel `reverb_apps`. Nilai lain, seperti `true` atau `60`, dulu berarti tanpa
  batas; kini nilai itu menghentikan boot, atau klien dari baris itu ditutup dengan
  `4100`. `"terminate_on_limit": "true"` atau `1` kini berlaku, dan menutup klien
  yang melewati batas.
- **Sebutkan setiap aplikasi satu kali saja di `ListAppProvider`**
  (`git grep -n ListAppProvider`): dua aplikasi dengan id atau key yang sama
  menghentikan boot.
- **Reverb di beberapa server: jalankan `dartisan migrate`.** Dengan
  `REVERB_SCALING_ENABLED=true`, aplikasi yang hanya berasal dari `REVERB_APPS`,
  `reverb_apps`, atau `withBroadcasting(apps:)` kini juga memerlukan tabel dari
  `CreateBroadcastingTables`, atau driver yang disebut `REVERB_SCALING_DRIVER`.
  Tanpa itu server tetap start, tetapi `Broadcast.send` melempar error, dan klien
  yang subscribe ditutup dengan `4100`.
- **Hapus `QueueConfig.check`** (`git grep -n "QueueConfig.check"`): method itu
  sudah tidak ada, dan server melakukan pemeriksaannya sendiri.
- **Dengan `APP_PROCESSES` di atas 1, biarkan systemd atau restart policy
  menjalankan server lagi**: server berhenti dengan exit code 1 bila tidak satu
  pun prosesnya melayani dan lima start berturut-turut gagal.
- **Izinkan `postgres: ^3.8.0`** bila `pubspec.yaml` Anda sendiri menyebut package
  itu (`git grep -n "postgres:" -- "*pubspec.yaml"`). `daravel` kini memerlukannya,
  dan tanpa itu `dart pub upgrade` tidak menemukan solusi.

### 1.32: yang gagal saat berjalan
<!-- sha256:4e659047e1da -->

- **Apakah halaman error atau layout-nya membaca session?** Cari di tempat view dan
  `withExceptions` Anda berada:
  `git grep -nE "sessionOrNull|request\.session|Session\.current" -- lib bootstrap`.
  Layout yang menampilkan pesan flash membacanya. Bila session disimpan di Redis
  atau di store cache, pembacaan itu melempar error selama store-nya mati, sehingga
  halaman error-nya ikut gagal. 1.31 lalu menjawab JSON `500` polos, atau error
  kedua; 1.32 mengirim status dan `Retry-After` dari error pertama, tetapi bukan
  halaman Anda. Agar
  halaman itu tampil, tanyakan `session.isUnavailable` sebelum membaca
  ([Halaman error buatan sendiri](responses.md#halaman-error-buatan-sendiri)).
- **Apakah ada renderer yang menjawab dengan melempar, atau yang memakai database
  atau Redis?** Apa yang dilempar `e.render<MyError>(...)` kini dianggap renderer
  yang gagal, dan jawabannya adalah jawaban `MyError` sendiri, `500`. Dulu error
  kedua bisa dijawab: `throw const ServiceUnavailableHttpException()`, exception
  yang punya renderer sendiri, atau pool yang habis, yang menghasilkan `503`. Untuk
  menjawab lain, kembalikan response, atau panggil `abort(503)`. Renderer yang
  memanggil `abort`, atau melempar `HttpException` di bawah 500 atau validasi yang
  gagal, tetap menjawab dengannya seperti semula, satu kali: bila renderer untuk
  error itu juga melempar, yang dijawab adalah error pertama.
- **Cari `is not registered` di log atau di `dartisan doctor`.** `AUTH_GUARD` yang
  tidak diisi berarti `token`. Bila Anda hanya mendaftarkan guard lain, misalnya
  `web`, maka `Gate`, dashboard, dan rate limit menganggap user yang sudah login
  sebagai tamu: `403` tanpa alasan. Itu bukan hal baru, tetapi kini diberitahukan,
  sekali setiap kali server atau perintah `dartisan` mem-boot aplikasi. Isi
  `AUTH_GUARD=web`, atau guard yang disebut route Anda. `doctor --production` mencetaknya
  sebagai catatan dan tidak gagal.
- **Jangan memakai `DB`, model, atau `Redis` sesudah `app.shutdown()`**
  (`git grep -n "shutdown()" -- test`): hasilnya `StateError`, sebelumnya koneksi
  baru dibuka. Di test, jalankan query lebih dulu. Hook `withShutdown` yang memakai
  Redis tempatnya di `ShutdownPhase.flush`, nilai bawaannya; log handler yang
  menulis ke Redis memerlukan hook seperti itu untuk baris-baris terakhirnya.
- **Panggil `Payment.checkout` sesudah transaksi, bukan di dalamnya**
  (`git grep -n "Payment.checkout"`): di dalamnya, di koneksi mana pun, hasilnya
  `StateError` sebelum gateway dihubungi. Pindahkan ke sesudah
  `await DB.transaction(...)`, atau ke `DB.afterCommit`
  ([Pembayaran](payments.md#menerima-pembayaran)).
- **Jadwalkan `payment:check --starting` setiap jam** bila Anda memanggil
  `Payment.checkout`:
  `schedule.command('payment:check', ['--starting']).hourly()`. Checkout yang
  gateway-nya tidak menjawab meninggalkan baris `pending`, yang oleh perintah ini
  diperbarui atau diakhiri. Perintah itu memerlukan `...paymentCommands`, dari
  `package:daravel_payments/commands.dart`, di `bootstrap/commands.dart`
  ([Rekonsiliasi](payments.md#rekonsiliasi)).
- **Periksa nilai yang Anda jadikan URL**
  (`git grep -nE "signedUrl\(|routeUrl\(|\.url\(|Routes\."`). Yang berikut kini
  `ArgumentError`; dulu URL-nya menuju route lain atau tidak menuju apa pun:
  - teks kosong untuk parameter wajib, atau `.` atau `..`;
  - untuk parameter domain (`{tenant}.example.com`), apa pun selain 1 sampai 63
    huruf, angka, `-`, dan `_`, atau nilai yang tidak diizinkan `where`-nya. Nama
    internasional ditulis sebagai `xn--…`;
  - `signature` atau `expires` di `query:` milik `signedUrl`. Untuk link yang
    punya masa berlaku, pakai `expires:`.
- **Kirim ulang signed link yang path-nya diawali `//`**: link itu tidak lolos
  lagi. `signedUrl` membuatnya untuk route seperti `/{path*}` dengan nilai yang
  diawali `/`.
- **Daftarkan `router.fallback()` juga di luar group domain**
  (`git grep -n "fallback("`) bila harus menjawab di semua host, misalnya untuk
  health check lewat alamat IP. Di dalam group dengan `domain`, fallback kini hanya
  menjawab di host domain itu.
- **SMTP: periksa port dan scheme server yang meminta login.** Login hanya dikirim
  bila server menawarkan `AUTH`, dengan TLS sesudah `STARTTLS`. Server yang meminta
  login tanpa menawarkannya kini menolak pesan, sering dengan `530`.
- **Lengkapi `HttpClient` yang Anda tulis sendiri** untuk
  `HttpClientFactory(clientFactory:)`, misalnya di test: request-nya memerlukan
  setter `followRedirects` dan `headers.set`, response-nya `isRedirect`. Tanpa itu
  setiap request berakhir dengan `NoSuchMethodError`, karena `Http` kini mengikuti
  redirect sendiri.
- **Await setiap `Queue.dispatch` untuk unique job di dalam transaksi.** Bila
  store lock mati, transaksi kini di-rollback juga ketika dispatch itu tidak
  di-await. Untuk commit tanpa job itu, tulis `Queue.dispatch(job).ignore()`.
- **Jangan memulai transaksi di listener database**
  (`git grep -nE "DB\.(listen|whenQueryingForLongerThan)|Transaction(Beginning|Committed|RolledBack)"`)
  kecuali transaksi itu sudah selesai saat body di sekelilingnya kembali: body itu
  kini selalu di-rollback.
- **Jangan melakukan panggilan lambat di dalam transaksi yang dimulai
  `DB.afterRollback`** (`git grep -n "afterRollback"`): sesudah sepuluh detik tanpa
  query, transaksi itu di-rollback bila ada pekerjaan lain yang menunggunya. Await
  transaksi bersarang sebelum query yang memerlukan hasil callback-nya.
- **MySQL dan MariaDB: pakai `DB.transaction`** sebagai ganti
  `START TRANSACTION`, `BEGIN`, atau `SET autocommit = 0` dalam panggilan
  tersendiri
  (`git grep -niE "start transaction|begin['; ]|autocommit|call " -- '*.dart'`
  menemukan lebih dari ini). Panggilan yang meninggalkan transaksi terbuka, juga
  sebuah procedure, menjadi `QueryException` dan di-rollback. `autocommit` tidak
  lagi berlaku untuk query berikutnya, dan itu tidak menimbulkan error: setiap
  query melakukan commit sendiri.
- **MySQL dan MariaDB dengan `HTTP_CANCEL_ON_TIMEOUT=enforce`: jangan
  meninggalkan query di dalam handler.** Query yang dimulai handler dan tidak
  ditunggu sebelum menjawab kini bisa dihentikan pada timeout request; dulu berjalan
  sampai selesai. Sejak 1.33 query itu kembali terus berjalan, paling lama sampai
  query timeout. Lint `unawaited_futures` menemukan yang ada di handler `async`.
  Await query itu, atau mulai di `request.defer`, job antrean, atau
  `CancellationToken.uncancellable`
  ([Operasional](operations.md#request-yang-melewati-timeout)).
- **PostgreSQL: migration yang diawali `SET TRANSACTION`**
  (`git grep -ni "set transaction"`) gagal, karena `migrate` lebih dulu meminta
  lock-nya di transaksi yang sama. Beri migration itu
  `bool get withinTransaction => false` dan buka transaksinya di dalamnya.
- **PostgreSQL: baca tanggal mulai tahun 275760 sebagai teks.** Cast tanggal
  melempar `FormatException` untuknya; dulu hasilnya null.
- **PostgreSQL: bind kata-kata untuk `tsquery` sebagai teks.** `DateTime` yang
  di-bind di sana dulu dibaca sebagai kata dalam tanda kutip, dan kini ditolak.
- **Dengan `CACHE_LIMITER=database`, panggil `RateLimiter.attempt` sebelum
  transaksi, bukan di dalamnya** (`git grep -niE "limiter.*\.attempt\("`). Di dalam
  `DB.transaction` di koneksi yang sama, `attempt` kini melempar error database yang
  mengakhiri transaksi itu, juga dengan `failClosed: true`: di PostgreSQL setiap
  error query, di database lain misalnya deadlock. Dulu limiter menghitung sendiri
  ([Rate limiting](routing.md#rate-limiting)).
- **`CACHE_STORE=database`: cari kunci cache yang bisa lebih panjang dari 255
  karakter**, termasuk `CACHE_PREFIX`, misalnya kunci yang dibuat dari URL.
  `Cache.put`, `remember`, dan `forever` kini melempar `ArgumentError` untuk
  kunci seperti itu, seperti `add` sejak dulu. SQLite selama ini menyimpannya;
  database lain menolak atau memotongnya. Pakai hash-nya sebagai kunci.
- **`Cache.flushLocks()` di store dari package lain** menjadi `UnsupportedError`
  bila store itu tidak memiliki `LockFlushingCacheStore`. Dulu tidak ada lock yang
  dilepas.
- **`daravel_mysql` dengan mode timeout `client`: tangkap
  `StatementTimeoutException`** (`git grep -n MySQLClientException`). Itulah
  `previous` dari `QueryException` sekarang, seperti di mode yang lain.
- **Test: `assertJsonStructure(structure, path)`** gagal bila tidak ada apa pun di
  `path`, juga untuk struktur kosong.
- **Sebutkan kolom untuk agregat mentah** pada query dengan `having`: bersama
  join, `sum(DB.raw('id'))` ditolak sebagai ambigu bila dua tabel memiliki kolom
  itu. Sebutkan yang dimaksud dengan `select(['orders.id'])`. Dengan `distinct()`,
  yang dibaca kini nilai kolom yang berbeda-beda, bukan nilai dari barisnya.
- **Teobiefy: biarkan `encryptResponse` memutuskan berdasarkan route**, bukan
  dari apa yang diatur handler: fungsi itu kini juga ditanya sebelum handler.
  Request tulis yang body-nya bukan objek dan membawa `X-Session-Id` yang tidak
  dikenal kini mendapat `409` sebelum handler, juga bila jawabannya tidak memuat
  apa pun untuk dienkripsi. Klien yang melakukan handshake saat mendapat `409`
  tidak perlu diubah.
- **Bersama Laravel, cari entri maintenance lama sebelum upgrade** bila keduanya
  menyimpan maintenance mode di satu tabel `cache`
  (`APP_MAINTENANCE_DRIVER=cache`, `CACHE_PREFIX` yang sama): Daravel kini ikut
  down saat Laravel down. Bila Laravel dulu dibiarkan down seterusnya, hapus
  baris dengan key `<CACHE_PREFIX>illuminate:foundation:down`, atau jalankan
  `dartisan up` sesudah upgrade
  ([Beberapa server](deployment.md#beberapa-server)).
- **Tambahkan `RestartSec=2` ke unit systemd Anda** untuk `queue:work` dan
  `schedule:work`. Worker dengan job yang melewati timeout kini berhenti di
  lebih banyak keadaan, dan dengan nilai bawaan systemd, setelah berhenti lima
  kali dalam 10 detik worker tidak dijalankan lagi.
- **Insert dan upsert lewat query tanpa kondisi**
  (`git grep -nE "\.(insert|insertOrIgnore|insertGetId|upsert)\("`, lalu cari
  `where`, join, atau limit di depannya, juga builder sebuah relasi). Keempatnya
  melempar `UnsupportedError`; dulu kondisinya diabaikan. Isikan nilainya ke
  barisnya, atau pakai `update()`.
- **Baca model beserta key-nya bila hendak menulisnya**
  (`git grep -n "select(\["`). `save()` yang membawa perubahan, `delete()`,
  `forceDelete()`, `restore()`, `refresh()`, `fresh()`, dan `increment()` melempar
  `MissingAttributeException` bila `select`-nya tidak memuat key. Dulu tidak ada
  baris yang tersentuh, atau baris milik key yang Anda isikan ke model itu.

### 1.32: yang memberi hasil lain, tanpa error
<!-- sha256:8848ecfa9a8c -->

- **JSON model di SQLite, MySQL, dan MariaDB: timestamp-nya berformat ISO 8601**,
  juga tanpa cast. Bila ada klien yang membaca `2024-01-02 10:20:30`, ubah klien
  itu, atau beri kolomnya `Cast.dateTimeFormat('Y-m-d H:i:s')`.
- **`validated()`: sebutkan setiap key array yang Anda baca**
  (`git grep -nE "['|](array|list|map)\b|Rules\.(array|list|map)\("`). `array`, `list`,
  atau `map` yang punya rule di bawahnya kini berisi key yang punya rule saja,
  seperti di Laravel sejak versi 9: `'user': 'array', 'user.name': 'string'` memberi
  `user` dengan `name` saja. Untuk mendapat array yang utuh, panggil
  `Validator.includeUnvalidatedArrayKeys()` di `boot` sebuah provider. Bila tidak
  satu pun key yang disebut itu dikirim, induknya juga tidak ada, dan
  `data.map('user')` melempar error: beri `required` pada salah satu key-nya, atau
  periksa `data.has('user')` dulu.
- **Validasi menolak beberapa nilai yang dulu lolos**: tanggal yang tidak ada
  (`2025-02-29`), angka yang melewati batas hanya pada digit yang tidak dimuat
  sebuah double (`1.0000000000000001` dengan `max:1`), dan, bila beberapa key
  mengenai satu field (`items.*.qty` dan `items.0.qty`), apa yang ditolak
  rule-rulenya bersama-sama: `numeric` pada satu key kini berlaku untuk `max:5` pada
  key yang lain.
- **`relatedKey` yang bukan primary key: periksa tabel pivotnya**
  (`git grep -n "relatedKey:"`). `attach`, `detach`, `sync`, dan `toggle` mengambil
  kolom itu dari model yang Anda berikan, seperti di Laravel; dulu yang diambil
  primary key-nya. Baris yang dulu dipasang lewat model berisi primary key:
  perbaiki.
- **Selesaikan subquery sebelum memberikannya ke query lain**
  (`whereIn`, `whereExists`, `joinSub`, `fromSub`, `selectSub`, `union`). Kondisi
  yang ditambahkan sesudahnya tidak lagi sampai ke query luarnya, begitu juga yang
  ditambahkan ke builder sesudah `get()`, `insert()`, atau `lazy()`-nya dipanggil.
- **`relatedQuery` pada model tanpa key tidak menemukan apa pun**
  (`git grep -n "relatedQuery"`). Dulu yang ditemukan adalah baris yang foreign
  key-nya `NULL`. Untuk mendaftarnya, minta langsung:
  `Category.query().whereNull('parent_id')`.
- **Periksa `firstOrCreate` sesudah `orWhere`**, juga `firstOrNew`,
  `createOrFirst`, `updateOrCreate`, dan `updateOrInsert`
  (`git grep -nE "(updateOrInsert|firstOrNew|firstOrCreate|createOrFirst|updateOrCreate)\("`).
  Yang dicari kini baris yang memenuhi kondisi query dan atributnya; dulu cukup baris
  yang memenuhi kondisi pertama saja. Untuk mempertahankannya, cari barisnya dengan
  `first()` dan tulis sendiri.
- **SQLite: `whereJsonContains` membandingkan seperti database lain**
  (`git grep -n "whereJsonContains("`). Nilai biasa dicari di dalam list, atau sebagai
  seluruh nilai JSON, tidak lagi di antara nilai sebuah objek, dan `1` bukan `true`.
  Sebutkan key-nya: `where('settings->theme', 'dark')`. Dengan `not: true`, baris yang
  kolom atau path-nya `NULL` tidak disertakan: untuk menyertakannya, gabungkan dalam
  satu grup dengan `orWhereNull`.
- **`Cache.flush()` dan `cache:clear` mempertahankan lock** bila lock dan nilai
  berada di satu database Redis. Untuk melepasnya, pakai `Cache.flushLocks()` atau
  `cache:clear --locks`.
- **`mailPanel` menampilkan HTML sebagai teks**, juga `mailButton` di dalamnya
  (`git grep -n "mailPanel("`). Tulis `<x-mail::panel>…</x-mail::panel>` di
  sekelilingnya.
- **`daravel_teorion`: sebutkan setiap kolom yang boleh dibaca klien** di
  `allowedWithColumns`. `?withs[]=author` kini hanya mengembalikan kolom yang
  disebut untuk `author`; tanpa entri, semuanya dikembalikan seperti sebelumnya.
  Tulis nama kolomnya saja: relasi yang entrinya hanya berisi nama seperti
  `users.name` tidak dimuat, dan ditolak di mode strict.
- **Log viewer mencari di entri seperti yang ditampilkan**, di halaman dan di
  `/log-viewer/api/entries` dan `/api/tail`. Nilai yang disamarkan tidak lagi
  ditemukan.
- **`latestOfMany`, `oldestOfMany`, dan `ofMany` berisi satu baris di setiap
  query**, juga di `delete()`
  ([di bawah](#latestofmany-berisi-satu-baris-di-setiap-query)).
- **PostgreSQL: perbaiki tanggal yang tersimpan** di array dan kolom teks
  ([di bawah](#postgresql-tanggal-di-array-dan-di-kolom-teks)), dan tulis sebuah
  hari di dalam list sebagai `DateTime.utc(2024, 7, 2)`.
- **PostgreSQL: periksa kode yang membaca nilai mentah**
  (`git grep -nE "UndecodedBytes|'-\.[0-9]"`). Range dengan batas `infinity` atau
  `-infinity` kini berupa teksnya, `[2024-01-01,infinity)`; `numeric[]` berupa list
  teks, `oid` dan `regclass` berupa `int`. Semuanya bukan lagi `UndecodedBytes`.
  `numeric` terbaca `-0.50`, bukan `-.50`.
- **Periksa tanggal yang Anda hitung di sebuah zona**
  (`git grep -nE "nowIn\(|TZDateTime"`). `startOfDay`, `endOfMonth`, `addMonths`,
  dan sejenisnya kini dihitung di zona tanggal itu, jadi total untuk "hari ini"
  bisa mencakup jam yang lain. Hapus koreksi buatan sendiri yang menggeser hasilnya
  sebesar offset. Kolom `Cast.date` menyimpan hari dalam UTC, yang untuk
  `Clock.nowIn('Asia/Jakarta').startOfDay` adalah hari sebelumnya: pakai
  `Cast.dateIn('Asia/Jakarta')`. Di `daravel_google`, `EventTime` di zona selain
  zona kalendernya kini menjadi saat yang disebutnya.
- **Tolak sendiri saat store rate limit mati**, bila selama ini Anda mengandalkan
  exception untuk itu (`git grep -nE "tooManyAttempts|availableIn|\.remaining\("`).
  Selama store mati, semuanya kini membaca hitungan server itu sendiri, kecuali
  sesudah error yang mengakhiri transaksi tempatnya dipanggil. Untuk
  menolak, pakai `attempt` dengan `failClosed: true`, atau limit dengan
  `failsClosed()` ([Rate limiting](routing.md#rate-limiting)).
- **`COMPAT_LARAVEL_VERSION` 8 sampai 11: password lama tidak berlaku lagi**
  ([di bawah](#bersama-laravel-8-sampai-11-password-lama-tidak-berlaku-lagi)).
- **`Process.run`, `pipe`, dan `pool`: arahkan output proses yang tetap berjalan di
  latar belakang ke file** (`git grep -nE "Process\.(run|pipe|pool)"`). Ketiganya
  kembali satu detik sesudah perintah selesai dan output-nya diam, dan tidak membaca
  lebih jauh.
- **`Str.trimChars`: sebutkan setiap karakter** (`git grep -n "trimChars("`).
  `'0-9'` berarti tiga karakter `0`, `-`, dan `9`, seperti `trim` di PHP, bukan
  semua angka.
- **S3: isi `AWS_URL`** bila `AWS_ENDPOINT` memuat user dan password dan URL publik
  Anda memerlukannya. URL yang dibuat disk tidak lagi membawanya.
- **Migration yang menulis nama migration lain ke tabel `migrations`**: migration
  lain itu kini dilewati bila gilirannya datang kemudian di run yang sama.
- **`daravel_reverb_client`: `connectionState` menjadi `disconnected` begitu
  `disconnect()` dipanggil**, bukan saat WebSocket sudah tertutup.

### 1.32: nama baru
<!-- sha256:cce69a2f7395 -->

Ganti nama milik Anda, atau sembunyikan nama dari package di import-nya, bila
`dart analyze` melaporkan bentrok:

- `package:daravel`: `CounterForgettingCacheStore`, `CursorOrderError`, dan
  `MachineCacheStore`
- `package:daravel_payments`: `PaymentFound`, `PaymentLookup`, dan
  `PaymentPaidTwice`
- `package:daravel_session`: `AuthenticateSessionMiddleware`
- `package:daravel_teorion`: `CursorPaginationException`

`withSession()` juga mendaftarkan alias middleware `auth.session`. Bila Anda punya
alias dengan nama itu (`git grep -n "auth\.session'"`), daftarkan sesudah
`withSession()`, atau beri nama lain.

### Bersama Laravel 8 sampai 11: password lama tidak berlaku lagi
<!-- sha256:6311b7ac9f03 -->

Berlaku untuk Anda hanya bila `COMPAT_LARAVEL_VERSION` bernilai 8, 9, 10, atau
11 (`git grep -n COMPAT_LARAVEL_VERSION`; periksa juga `.env`, yang tidak dilacak
git). Mulai 12, nilai bawaannya, keduanya sudah berlaku.

- Remember cookie yang dibuat dengan password lama tidak me-login siapa pun. User
  yang mencentang "remember me" di dua perangkat lalu mengganti password di salah
  satunya mendapat halaman login di perangkat lain begitu session-nya habis.
- Login menyimpan `password_hash_<guard>` di session, seperti
  `AuthenticateSession` di Laravel 8 sampai 11. Bila aplikasi Laravel yang memakai
  session yang sama menjalankan middleware itu dan password sudah berganti sejak
  login, session berakhir pada request pertamanya. Sebelumnya user tetap login.

Tidak ada pengaturan untuk kembali ke perilaku lama.

### Password baru bisa me-logout perangkat lain milik user
<!-- sha256:dfe942a13ddb -->

Berlaku untuk Anda bila user login dengan session, dan tidak mengubah apa pun
sebelum Anda mengaktifkannya. Saat ini password baru tidak mengakhiri session mana
pun: siapa pun yang memegangnya tetap login sampai logout atau masa berlakunya
habis. Untuk mengakhirinya, seperti `AuthenticateSession` milik Laravel:

```dart
.withSession(authenticateSessions: true)
```

Sebelum mengaktifkannya:

- Setiap request web dengan session yang login lalu membaca user-nya. Selama data
  user tidak bisa dibaca, jawabannya `503`.
- Route yang menyimpan password baru harus menyimpan user dari `guard.user()`; bila
  tidak, perangkat yang memanggilnya ikut logout
  ([Setelah password diganti](sessions.md#setelah-password-diganti)).
- Hapus `auth.session` dari route web yang menyebutnya sendiri: group `web`
  sudah memuatnya.
- Aplikasi Laravel yang berbagi session juga memerlukan
  `$middleware->authenticateSessions()`. Atur `COMPAT_LARAVEL_VERSION` di sini ke
  versinya, dan ke 11 bila itu 12 sebelum 12.45.

User yang mengganti password sejak login terakhirnya lalu perlu login sekali lagi.
Jalan kembalinya: hapus lagi argumen itu.

Dengan atau tanpa argumen itu, remember cookie yang dibuat dengan key yang kini ada
di `APP_PREVIOUS_KEYS` tetap bisa me-login user-nya. Untuk mengakhiri semuanya,
hapus key lama dari daftar itu.

### Nama session guard tidak boleh memuat titik
<!-- sha256:66d446baaea0 -->

Berlaku untuk Anda hanya bila `withAuth` mendaftarkan session guard dengan titik
di namanya, seperti `my.app`:
`git grep -nE "\.session(<.*>)?\(|SessionGuard(<.*>)?\("` menemukannya. Boot
berhenti dengan `ConfigException` yang menyebut nama guard itu.

Beri nama tanpa titik, serentak di semua tempat. `git grep -nF "my.app"`
menemukan tempatnya; periksa juga `.env`:

- `withAuth`, `AUTH_GUARD`, `ACTIVITY_LOGGER_AUTH_GUARD`.
- Middleware yang menerima nama guard: `auth:`, `role:`, `permission:`,
  `role_or_permission:`.
- `Auth.guard(...)`, `auth.shouldUse(...)`, dan setiap argumen `guard:`, juga di
  dalam test.
- Aplikasi Laravel yang berbagi session. Dengan spatie/laravel-permission, kolom
  `guard_name` di sana juga memuat nama itu. `PERMISSION_GUARD` di sini mengikuti
  isi kolom tersebut, bukan nama di `withAuth`.

User guard itu perlu login sekali lagi, termasuk yang memakai "remember me". Jalan
kembali ke 1.31 adalah nama lama.

### `APP_KEY` berisi satu byte berulang tidak bisa boot
<!-- sha256:9636668b4f19 -->

Berlaku untuk Anda hanya bila `APP_KEY` adalah placeholder: satu byte yang
diulang 32 kali. Dalam base64, kunci seperti itu tampak sebagai empat karakter
yang sama berulang-ulang, seperti `base64:AAAAAAAA...` atau
`base64:BwcHBwcH...`. Periksa kunci di setiap environment: di `.env`, di
pengaturan container, dan di CI. Boot kini berhenti dengan `ConfigException`,
juga untuk `migrate` dan perintah lain. Hanya `APP_ENV=testing` yang tetap boot
dengannya dan mencatat peringatan. Kerjakan berurutan:

1. Bila ada data tersimpan yang dienkripsi dengan placeholder (`Crypt`, cast
   terenkripsi), salin placeholder itu dari `APP_KEY` ke `APP_PREVIOUS_KEYS`
   sebelum Anda menggantinya. Di sana kunci itu tetap mendekripsi, dan setiap boot
   mencatat peringatan. Enkripsi ulang data itu, lalu hapus kuncinya. Bila tidak
   ada, jangan cantumkan: selama kunci itu tercantum, cookie yang dibuat dengannya
   tetap berlaku, dan siapa pun bisa membuatnya dengan kunci yang bukan rahasia.
2. Pasang kunci baru: `dartisan key:generate --force`, karena placeholder dihitung
   sebagai kunci yang sudah diisi, atau `dartisan key:generate --show` untuk kunci
   yang tidak disimpan di `.env`. Aplikasi Laravel yang berbagi kunci itu juga
   perlu memakai kunci baru.
3. Beri kunci lain, langsung di kodenya, pada test yang boot dengan `APP_ENV` lain
   atau tanpa `APP_ENV`: `dartisan key:generate --show` mencetak satu kunci.

User dari guard JWT yang menandatangani dengan `APP_KEY` login sekali lagi, apa
pun isi `APP_PREVIOUS_KEYS`. Tanpa kunci lama di daftar itu, user dengan session
juga login sekali lagi, dan signed URL yang sudah terkirim tidak berlaku lagi.

Tidak ada pengaturan untuk kembali ke perilaku lama.

### PostgreSQL: tanggal di array dan di kolom teks
<!-- sha256:888b607cc357 -->

Menyangkut Anda bila aplikasi mengikat `DateTime` ke kolom `text` atau
`varchar`, atau list-nya ke `timestamp[]`, `text[]`, atau `varchar[]`. Catatan
upgrade di changelog menjelaskan cara mendaftar kolom-kolomnya dan apa isi
masing-masing. Perbaiki baris lama selagi aplikasi dihentikan, sebelum versi
baru dijalankan, semua tabel dan kolom dalam satu transaksi:

```sql
BEGIN;
CREATE TABLE dates_corrected_132 AS SELECT now() AS corrected_at;
UPDATE shifts SET starts = ARRAY(
  SELECT d AT TIME ZONE 'Europe/Berlin' AT TIME ZONE 'UTC'
  FROM unnest(starts) WITH ORDINALITY AS u(d, n) ORDER BY n)
WHERE array_ndims(starts) = 1;
UPDATE shifts SET notes = ARRAY(
  SELECT CASE
    WHEN d ~ '^[1-9]\d{3}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3,6}[+-]\d\d:\d\d$'
    THEN to_char(d::timestamptz AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS')
      || substring(d FROM '\.\d+') || 'Z'
    ELSE d END
  FROM unnest(notes) WITH ORDINALITY AS u(d, n) ORDER BY n)
WHERE array_ndims(notes) = 1
  AND notes::text ~ 'T\d\d:\d\d:\d\d\.\d{3,6}[+-]\d\d:\d\d';
UPDATE shifts SET note = btrim(note::text, '''')
WHERE note::text ~
  '^''\d{4,6}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3,6}Z( BC)?''$';
COMMIT;
```

- `UPDATE` yang pertama harus mengubah sebuah baris satu kali saja, dan tidak
  boleh mengenai baris yang ditulis versi baru: keduanya akan membuat waktunya
  bergeser. Karena itu script ini diawali dengan membuat tabelnya sendiri. Bila
  script dijalankan lagi, tabel itu sudah ada, sehingga script gagal dan tidak
  mengubah apa pun. Hapus tabel itu setelah upgrade selesai.
- `starts` adalah `timestamp[]` dari proses yang tidak berjalan di UTC: ganti
  `Europe/Berlin` dengan zona proses itu, dan ulangi statement-nya untuk setiap
  kolom seperti itu. Lewati untuk proses di UTC, dan kecualikan baris yang
  list-nya memang sudah UTC. Nilai lama tidak menunjukkan bagaimana ia ditulis:
  bandingkan sebuah baris dengan waktu yang Anda ketahui, misalnya
  `created_at`-nya. Jam yang terjadi dua kali di musim gugur dianggap sebagai yang
  kedua, karena nilai lama tidak membedakan keduanya.
- `notes` adalah `text[]` atau `varchar[]`, `note` kolom teks: juga satu
  statement untuk setiap kolom. Tanggal dikenali dari bentuk yang ditulis versi
  lama. Di dalam list bentuk itu adalah ISO 8601 dengan offset, jadi teks Anda
  sendiri yang bentuknya persis sama ikut menjadi waktu yang sama dalam UTC.
  Tahun sebelum 1000 atau sesudah 9999 di dalam list dibiarkan apa adanya.
- `date[]` tetap menyimpan harinya. Tanggal yang dimasukkan SQL Anda sendiri ke
  JSON atau ke teks yang lebih panjang (`jsonb_build_object('at', ?::text)`)
  tetap bertanda kutip: perbaiki di tempatnya.

### `latestOfMany` berisi satu baris, di setiap query
<!-- sha256:8cb2dfac2c2b -->

Berlaku untuk Anda bila sebuah model punya relasi seperti itu:
`git grep -nE "(latest|oldest)OfMany|\.ofMany\("`.

Eager loading selalu memberi satu baris. Query relasinya tidak: query itu
membaca, mengubah dan menghapus semua baris milik parent, secara berurutan.
Sekarang isinya hanya baris terpilih, seperti di Laravel, begitu juga `whereHas`,
`withCount` dan agregat lain:

- `user.relatedQuery<Order>('latestOrder').delete()` menghapus satu order;
  sebelumnya semuanya terhapus.
- Kondisi yang Anda tambahkan menyaring baris terpilih. `.where('status', 'paid')`
  tidak menemukan apa pun bila order terakhir belum dibayar; sebelumnya `first()`
  memberi order terakhir yang sudah dibayar. Untuk hasil yang sama, pakai relasi
  `HasMany`:
  `user.relatedQuery<Order>('orders').where('status', 'paid').orderBy('id', 'desc').first()`.

Lihat [Tambahan untuk relasi](orm.md#tambahan-untuk-relasi).

### Kembali ke 1.31
<!-- sha256:7e9db8f89c95 -->

Kode Anda kembali bersama package-nya, karena kode yang memakai sesuatu yang baru,
seperti `authenticateSessions:`, tidak bisa dikompilasi dengan 1.31.

- **Di server**, arahkan `current` ke rilis sebelumnya, lalu restart server,
  worker, dan scheduler ([Deployment](deployment.md#vps-dengan-systemd-dan-caddy)).
- **Di project**, kembalikan revisi sebelum upgrade beserta `pubspec.yaml` dan
  `pubspec.lock`-nya, lalu jalankan `dart pub get --enforce-lockfile`. Bundle yang
  dibangun dengan 1.32 tidak boleh di-deploy lagi: build ulang.

1.32 tidak membawa migration sendiri, jadi tidak ada yang perlu di-rollback.
Session, remember cookie, job di antrean, nilai di tabel cache, signed link, dan
maintenance mode yang disimpan di file (`APP_MAINTENANCE_DRIVER=file`, nilai
bawaannya) yang dibuat 1.32 tetap berfungsi dengan 1.31. Yang berikut tidak kembali
dengan sendirinya:

- **`.env`.** Bila Anda sudah memasang `APP_KEY` baru, pertahankan, beserta
  `APP_PREVIOUS_KEYS`: bila key lama dikembalikan, siapa pun yang login sejak itu
  harus login sekali lagi. Session guard yang namanya Anda ganti juga mendapat nama
  lamanya kembali di sana.
- **Pembayaran.** Jalankan `dartisan payment:check --starting` sebelum kembali;
  perintah ini memeriksa pembayaran yang dimulai lebih dari 15 menit lalu. 1.31 tidak
  melanjutkan pembayaran yang dimulai 1.32: `Payment.checkout` kedua untuk order itu
  menghubungi gateway, lalu gagal dengan `UniqueConstraintViolationException`. Hapus
  perintah itu dari crontab, karena 1.31 tidak mengenal `--starting`.
- **Tanggal PostgreSQL.** 1.31 kembali menulisnya dalam bentuk lama, jadi
  `where('note', date)` tidak menemukan baris yang diperbaiki script atau ditulis
  1.32. Saat Anda upgrade lagi, perbaiki hanya baris yang ditulis 1.31 sejak itu:
  statement untuk `timestamp[]` akan menggeser baris lainnya untuk kedua kali.
- **JSON model.** Timestamp-nya kembali menjadi `2024-01-02 10:20:30` di SQLite,
  MySQL, dan MariaDB. Buat klien Anda bisa membaca kedua bentuk sebelum upgrade.

Selama server dari kedua versi berjalan, seperti pada rolling deploy:

- **Aktifkan `authenticateSessions` setelah semuanya berjalan di 1.32.** Bila tidak,
  password yang diganti di server 1.31 juga mengakhiri session user di perangkat itu
  sendiri, pada request berikutnya ke server 1.32.
- **Jangan biarkan keduanya menulis tanggal PostgreSQL** di array atau kolom teks:
  masing-masing hanya menemukan teks yang ditulisnya sendiri. Hentikan aplikasi untuk
  upgrade itu.
- **Redis, dengan lock dan nilai di satu database:** `Cache.flush()` di server 1.31
  juga melepas lock milik 1.32, dan 1.31 tidak melepas lock yang diambil 1.32 untuk
  owner berupa angka atau JSON. Lock itu berakhir saat waktunya habis.

## Upgrade ke 1.31
<!-- sha256:d7767e6a6632 -->

Bagian ini untuk aplikasi yang berjalan di Daravel 1.30.x, baik berhenti di
1.31 maupun lanjut ke 1.32. Isinya apa yang harus Anda kerjakan, dimulai dari
perubahan yang mengenai paling banyak aplikasi. Setiap butir menyebutkan cara
mengetahui apakah butir itu berlaku untuk Anda, apa yang berubah, dan jalan
kembalinya; nomor butir di dalamnya adalah nomornya sendiri. Aplikasi yang
masih di 1.29 mengerjakan [Upgrade ke 1.30](#upgrade-ke-130) di bawah lebih
dulu.

### Sebelum deploy 1.31
<!-- sha256:2ffee49dd1b9 -->

1. Baca [Menulis dengan limit, offset, atau
   join](#menulis-dengan-limit-offset-atau-join). Sampai sekarang penulisan
   seperti itu mengenai lebih banyak baris daripada yang dimaksud query-nya,
   jadi bagian ini menyangkut data yang mungkin sudah hilang.
2. Baca [Periksa policy Anda](#periksa-policy-anda). Upgrade tidak
   mengubahnya, dan hanya bagian inilah yang menyangkut siapa yang boleh
   melihat data Anda.
3. Bila Redis menyimpan cache, session, atau antrean Anda, atau bila ada
   alert yang menghitung jawaban `500`, baca [Saat Redis
   mati](#saat-redis-mati).
4. Lakukan upgrade, lalu biarkan alatnya mencari apa yang bisa ditemukan:

   ```bash
   dartisan self-update     # a dartisan of 1.30 does not know what 1.31 removed
   dartisan upgrade         # moves the packages, names the files that use it
   dart fix --apply
   dart analyze
   dart test
   ```

5. Telusuri butir bernomor di bawah. Butir-butir berikut sampai ke server produksi
   tanpa perubahan pada kode Anda:
   - `migrate` memegang lock di koneksi databasenya sendiri (butir 1).
   - Model memberikan salinan list, map, dan byte miliknya, dan nilai yang
     hanya berbeda bentuk tidak lagi dianggap perubahan (butir 2).
   - Transaksi yang selesai sebelum transaksi di dalamnya berakhir akan
     di-rollback (butir 3).
   - Job antrean yang melewati timeout-nya dihentikan pada query, lock,
     dispatch, atau panggilan HTTP berikutnya (butir 4).
   - Dalam rolling deploy, yang men-dispatch unique job di-deploy lebih dulu
     (butir 5).
   - Cookie session bersifat `Secure` bila `APP_URL` memakai `https`
     (butir 6).
   - Mesin kecil bisa menjalankan lebih sedikit isolate HTTP, dan urutan
     hook shutdown berubah (butir 7).
   - Dengan `APP_PROCESSES` di atas 1, server yang menyimpan rate limit atau
     unique lock di `array` tidak mau start (butir 7).
   - `paginate()` menyebut total yang lain untuk query yang dikelompokkan
     (butir 8).
   - Di SQLite, migration yang membuat ulang trigger setelah mengubah tabelnya
     bisa gagal, begitu juga migration PostgreSQL yang mengganti sendiri
     `CHECK` milik sebuah `enumeration` (butir 9).
   - JWT yang ditulis dalam bentuk tidak lazim ditolak (butir 12).

Yang ditemukan alatnya, sehingga tidak perlu Anda cari sendiri:

| Perintah | Yang ditemukan |
| :-- | :-- |
| `dart fix --apply` | memperbaiki `AuthManager(onWarning:)` dan `mcpRefusedCommands` (butir 14) |
| `dartisan upgrade` | menyebut setiap file Dart yang memakai sesuatu yang dihapus 1.31 (butir 14), dan klien Flutter yang lama (butir 11) |
| `dart analyze` | sisa butir 14, bentrokan nama di butir 15, method `shutdown` milik Anda di sebuah provider (butir 7); setelah digenerate ulang, field yang wajib dikirim klien Flutter (butir 11) dan timestamp yang menjadi `DateTime` (butir 10) |
| `dartisan lint` | transaksi di dalam transaksi yang tidak di-await (butir 3) |
| `dartisan model:sync --check` | model yang tipe timestamp-nya berubah (butir 10) |
| `dartisan migrate` | memberi tahu, sebelum mengubah apa pun, bahwa pooler atau file lock SQLite menghalangi (butir 1), dan menyebut trigger, index, atau view yang menghentikan sebuah perubahan (butir 9) |
| `dartisan doctor` | jumlah isolate dan alasannya (butir 7); pengaturan yang membuat server tidak mau start (butir 7 dan 10); dengan `--production`, cookie session yang tidak `Secure` di `https` (butir 6) |

Sisanya tidak ditemukan alat mana pun: penulisan dengan limit, offset, atau
join, serta butir 2, 4, 5, 8, 12, dan 13, memerlukan pencariannya
masing-masing.

Jalan kembali ke 1.30 adalah `pubspec.yaml` dan `pubspec.lock` yang lama dari
git, lalu `dart pub get`. Jangan menulis `^1.30.0` untuk itu, karena
constraint tersebut juga mengizinkan 1.31. 1.31 tidak membawa migration
sendiri. Bila Anda memakai unique job, baca butir 5 sebelum kembali.

### Menulis dengan limit, offset, atau join
<!-- sha256:624a47dd1419 -->

Yang terdampak: kode yang memanggil `update`, `increment`, `decrement`, atau
`delete` pada query dengan limit, offset, atau join, baik di `DB.table(...)`,
di model (termasuk `restore` dan `forceDelete`), maupun di relasi. Di semua
rilis sampai sekarang, penulisan seperti itu hanya membawa kondisi `where`
dan membuang sisanya tanpa pemberitahuan. Kode ini menghapus semua baris yang
pending, bukan sepuluh:

```dart
await DB.table('jobs').where('status', 'pending').orderBy('id').limit(10).delete();
```

Cari query-nya, lalu perhatikan rantai yang berakhir dengan salah satu
penulisan itu:

```bash
git grep -nE '\.(limit|take|offset|skip|forPage)\(|[jJ]oin(Sub)?\(($|.?[A-Za-z_])' -- '*.dart'
```

**Periksa apa yang sudah dilakukan masing-masing pada data Anda**: upgrade
tidak mengembalikan baris yang hilang. Mulai 1.31 penulisan itu hanya mengenai
baris yang akan dikembalikan `get()`. Kode yang mengandalkan jangkauan lama
kini menyisakan baris: hapus limit atau join-nya bila memang semua baris yang
Anda maksud.

Yang tidak bisa dipenuhi pernyataan SQL-nya melempar `UnsupportedError`, dan
tidak ada yang ditulis:

- di semua database: `groupBy`, `having`, `union`, `fromSub`, `distinct`
  dengan limit atau offset, row lock dengan join, dan pada join, nilai untuk
  kolom milik tabel lain;
- di MySQL dan MariaDB: `offset`, limit dengan join, dan limit dengan urutan
  menurut alias yang di-select;
- di PostgreSQL: `rightJoin`.

Untuk kasus-kasus itu, baca dulu key-nya (`pluck('id')`), lalu tulis dengan
`whereIn('id', keys)`. Dua hal lagi yang perlu diketahui:

- Di PostgreSQL, `delete` dengan limit, offset, atau join mengunci barisnya
  lebih dulu, jadi user database juga memerlukan hak `UPDATE` pada tabel itu.
- `delete(id)` setelah `orWhere` hanya menghapus baris itu, bila cocok. Dulu
  baris lain yang memenuhi kondisi pertama ikut terhapus.

Tidak ada pengaturan yang mengembalikan pernyataan SQL yang lama. Daftar
lengkapnya ada di [Mengubah atau menghapus sebagian
baris](database.md#mengubah-atau-menghapus-sebagian-baris).

### Periksa policy Anda
<!-- sha256:a4881b48fdfc -->

Yang terdampak: aplikasi dengan policy yang ditulis `dartisan make:policy
--model` sebelum 1.31, juga lewat `make:model --policy` atau `--all`. Policy
itu mengizinkan semua orang, termasuk tamu, untuk `viewAny` dan `view`, dan
mengizinkan setiap user yang login untuk `create`. Hanya `update` dan
`delete` yang ditolak sampai Anda menulis aturannya. Mulai 1.31 perintah itu
menulis policy yang menolak kelimanya, seperti di Laravel, tetapi **policy
yang sudah Anda punya tidak berubah**.

Cari semuanya, lalu baca setiap jawabannya:

```bash
git grep -nE -A1 '(viewAny|view|create)\(Authenticatable\?' -- '*.dart'
```

`=> true` dan `=> user != null` adalah tulisan perintah itu. Biarkan bila
memang itu maksud Anda (katalog publik), dan di tempat lain tulis aturan Anda,
misalnya `=> user is User && user.isEditor`. Tiga hal lagi yang perlu
diketahui:

- Policy hanya berlaku di tempat yang menanyakannya: `Mw.can(...)` atau
  `can:update,post` di route, `Gate.allows`, `Gate.authorize`. Route yang
  tidak menanyakannya terbuka bagi siapa pun yang bisa mencapainya, apa pun
  isi policy-nya.
- Stub yang sudah Anda publish (`stub:publish`) tetap dipakai: ubah juga
  `policy.model` di sana, atau policy berikutnya akan terbuka lagi.
- `UserPolicy` di proyek baru mengizinkan semua orang untuk `view` seorang
  user, juga di 1.31. Tidak ada route proyek baru yang menanyakannya; route
  yang Anda tambahkan mungkin menanyakannya.

### Saat Redis mati
<!-- sha256:1650d1618128 -->

Yang terdampak: aplikasi dengan `daravel_redis`, dan setiap alert, dashboard,
atau klien yang menghitung jawaban `500`. Selama Redis tidak bisa dihubungi,
atau menjawab bahwa ia tidak bisa melayani (sedang memuat data, menjadi
replica, atau cluster-nya mati), aplikasi menjawab seperti ini:

| Yang dilakukan request | 1.30 | 1.31 |
| :-- | :-- | :-- |
| membaca dengan `Cache.get` | dilayani, sebagai miss | sama |
| `Cache.remember`, `rememberForever`, `flexible` | `500` | dilayani; nilainya dihitung ulang setiap kali, satu perhitungan pada satu waktu di tiap isolate |
| `Cache.put`, lock, job yang di-push, dan error-nya tidak ditangkap | `500` | `503` dengan `Retry-After` |
| menanyakan siapa yang login lewat session yang disimpan di Redis, logout, atau mengubah session itu | `503` (`419` untuk `POST` di balik pemeriksaan CSRF), dan semua orang tetap login sesudahnya | `503`, juga untuk `POST` itu |
| hanya membaca session itu | seolah session-nya kosong | `503` |
| membawa cookie remember, atau login dan Redis menerima session barunya | dikenali dari cookie-nya, dan berhasil login | sama |
| login seperti itu lalu logout dalam request yang sama | logout | `503`, dan login yang baru tetap berlaku |
| halaman di grup `web` yang tidak pernah menyentuh session-nya | dilayani untuk pengunjung dengan cookie session, `500` untuk yang tanpa cookie | dilayani |
| membawa JWT yang denylist-nya ada di Redis | `503` | sama |
| datang saat situs sedang `down`, yang disimpan dengan `APP_MAINTENANCE_DRIVER=cache` | dilayani, seolah situsnya aktif | halaman maintenance; server yang start selama gangguan menjawab `503` di semua route, juga bila situsnya aktif |
| `/up/ready`, Redis hanya untuk cache atau antrean | `503` di semua instance | `200` dengan `"status": "degraded"`, setelah Redis pernah tercapai sejak start |
| `/up/ready`, session atau denylist JWT ada di Redis | `503` | sama |

`503` di tabel ini adalah jawaban bawaan. Renderer Anda sendiri didahulukan: dengan
`e.render<Object>` yang menjawab `500` untuk semua yang tidak dikenalnya,
`Cache.put` tanpa Redis dan pool yang habis tetap `500`
(`git grep -nE "render<(Object|Exception|HttpException)>"`).
[Halaman error buatan sendiri](responses.md#halaman-error-buatan-sendiri)
menunjukkan renderer yang membedakannya.

Pool database yang habis (`PoolExhaustedException`) kini juga `503` dengan
`Retry-After`, yang sebelumnya `500`, dengan atau tanpa Redis. Dashboard,
`daravel_mcp`, dan `daravel_teobiefy` menjawab `503` di tempat yang dulu
dijawab `403`, `404`, `406`, `409`, atau `500` selama gangguan.

Yang perlu dikerjakan:

- **Alert pada `500`** tidak lagi melihat Redis yang mati atau pool yang
  habis. Hitung juga `503`, di `http_requests_total{status}` atau di proxy.
- **Alert pada `/up/ready`** tidak lagi melihat Redis yang hanya dipakai
  untuk cache atau antrean. Pantau metrik baru
  `health_check_up{check="redis"}`, yang saat itu bernilai `0`, atau baris
  log `Readiness check [redis] failed`. Begitu juga `check="cache"` bila Anda
  memakai `CacheHealthCheck` dengan store seperti itu.
- **Alert pada jumlah baris log** melihat lebih sedikit: error seperti ini
  dicatat paling banyak sekali per detik, dengan jumlah sisanya di
  `suppressed`.
- **Database Anda** menanggung beban `Cache.remember` selama Redis mati.
- **`throttle`** dihitung oleh setiap server sendiri (setiap proses bila
  `APP_PROCESSES` di atas 1) selama store-nya tidak bisa menghitung, jadi
  klien yang melewati limitnya mendapat `429` juga selama gangguan. Limit
  `gcra()` dan `slidingWindow()` sementara itu dihitung dalam jendela waktu
  tetap.
- **Klien** sebaiknya mengulang `503` setelah `Retry-After`-nya, 1 sampai 3
  detik. Itu aman untuk request yang hanya membaca. Request yang menulis
  mungkin sudah menulis sebelum Redis gagal (pesanan tersimpan, lalu job-nya
  tidak bisa di-push), jadi ulangi hanya di route dengan `.idempotent()`.
  Kirim `Idempotency-Key` yang sama. Jawaban dengan `Idempotency-Replayed`
  adalah hasil percobaan pertama, juga bila gagal (`ApiException.replayed` di
  klien Flutter hasil generate): percobaan lain memerlukan key baru. Klien
  `daravel_teobiefy` menyegel ulang body-nya di setiap percobaan.
- **Session handler atau cache store buatan Anda** memberi jawaban yang sama
  hanya bila melempar apa yang diharapkan framework:
  `ServiceUnavailableHttpException` dari `read` dan `write` milik handler,
  `CacheUnreachableException` dari store.
- **Kode yang menangkap error dari cache** di sekitar `session.invalidate()`,
  `session.regenerate(destroy: true)`, `CacheSessionHandler`, atau
  `TeobiefySessions` kini mendapat `ServiceUnavailableHttpException`, dengan
  error itu sebagai `cause`-nya.

Jalan kembalinya, di tempat Anda membutuhkannya:

- `REDIS_HEALTH_CRITICAL=true` membuat `/up/ready` gagal selama Redis mati,
  seperti di 1.30.
- `request.session.isUnavailable` memberi tahu sebuah halaman bahwa
  session-nya tidak bisa dibaca, sehingga halaman itu bisa menampilkan apa
  yang dilihat tamu, bukan `503`.
- Renderer mengembalikan `500` untuk error dari cache dan pool. Tulis di dalam
  `withExceptions` yang sudah ada di `bootstrap/app.dart`; yang kedua akan
  menggantikannya:

```dart
.withExceptions((e) {
  Response failed(Object error, Request request) =>
      Response.json({'message': 'Server Error'}, status: 500);
  e.render<PoolExhaustedException>(failed);
  e.render<CacheUnreachableException>(failed);
})
```


### 1. `migrate` memegang lock database
<!-- sha256:fa9c1e53d031 -->

Yang terdampak: setiap aplikasi yang menjalankan migration. `migrate`,
`migrate:rollback`, `migrate:reset`, dan `migrate:fresh` sekarang memegang
lock dari awal sampai akhir, sehingga dua rilis yang start bersamaan tidak
menjalankan migration yang sama dua kali. Yang kedua menunggu paling lama 60
detik, lalu gagal dengan exit code 1 tanpa mengubah apa pun. Di sebagian
besar aplikasi tidak ada hal lain yang terlihat. Cara mengetahuinya: jalankan
`dartisan migrate` sekali di tempat Anda men-deploy, juga bila tidak ada yang
perlu dimigrasi. Yang perlu diperhatikan:

- **Satu koneksi tambahan.** Lock ini memakai koneksinya sendiri, di luar
  `DB_POOL_SIZE`. User database yang dibatasi pada satu koneksi tidak bisa
  menjalankan migration.
- **PgBouncer** harus memberi dua koneksi server untuk setiap rilis yang
  bermigrasi, dan satu untuk setiap rilis yang menunggu (dua dalam mode
  session). Dengan
  `default_pool_size=1`, `migrate` gagal dengan `MigrationLockException` yang
  menyebutkan sebabnya.
- **SQLite** mendapat file kosong di sebelah database,
  `database.sqlite-migrate`, yang tetap ada di sana. User yang menjalankan
  migration harus bisa menulisnya. `.gitignore` dari `dartisan new` sudah
  mencakupnya (`*.sqlite-*`); tambahkan satu baris bila file Anda berekstensi
  lain.
- **Migration yang lama.** Isi `DB_MIGRATION_LOCK_TIMEOUT` dengan jumlah detik
  yang lebih besar dari migration terlama Anda, bila beberapa rilis bisa
  start bersamaan.
- **Cluster yang menolak `GET_LOCK`** (Percona XtraDB Cluster dalam mode
  `ENFORCING`) memerlukan jalan kembali di bawah ini.

Jalan kembalinya: `DB_MIGRATION_LOCK_TIMEOUT=off` menjalankan migration tanpa
lock, seperti di 1.30 ([Database](database.md#migrasi)). Koneksi default yang
Anda tambahkan di kode (`withDatabaseConnection`) tidak membaca variabel itu:
beri `options: {'migration_lock_timeout': 'off'}`, atau jumlah detiknya.

### 2. Model: apa yang dihitung sebagai perubahan
<!-- sha256:782b4af28f15 -->

Yang terdampak: kode yang menanyakan ke model apa yang berubah, dan kode yang
mengedit list, map, atau byte di tempat. Status sebuah model sekarang
mengikuti Laravel.

```bash
git grep -nE '(getChanges|wasChanged|getDirty|isDirty|isClean|replicate|(in|de)crement)\(|\.original\b' -- '*.dart'
git grep -nE 'Cast\.(json|custom|vector)|attributes: *\{|ModelObserver<|table\.(jsonb?|binary)\(' -- '*.dart'
```

Pencarian pertama menemukan kode yang bertanya. Yang kedua menemukan
observer, dan atribut yang bisa berisi list, map, atau byte: periksa apa yang
dilakukan kode Anda dengannya.

- **List, map, atau byte yang dibaca dari model adalah salinan.** Editan di
  tempat akan hilang kecuali Anda menyimpannya kembali ke model:

  ```dart
  post.setAttr('tags', [...post.getAttr<List<Object?>>('tags'), 'new']);
  ```

  Tulis tipe yang Anda pakai saat membacanya di tempat lain, misalnya
  `List<String>` untuk `text[]` di PostgreSQL. Setiap pembacaan menyalin
  seluruh nilainya, jadi baca nilai yang besar sekali saja, sebelum
  perulangan.
- **Di observer `created`, `updated`, dan `saved`**, `isDirty()` bernilai true
  untuk apa yang ditulis save itu, yang dulu false. Di `saved` nilainya
  menunjukkan apakah save ini menulis sesuatu; `wasChanged()` di sana bisa
  berbicara tentang save sebelumnya.
- **Setelah insert**, `getChanges()` kosong dan `wasChanged()` bernilai false.
  Baca `attributes`, dan tanyakan `wasRecentlyCreated`. Insert setelah
  `delete()` mengisi `created_at` dengan waktu yang baru.
- **Setelah `save()` yang tidak menulis apa pun**, `getChanges()` masih berisi
  perubahan dari save sebelumnya. Tanyakan `isDirty()` sebelum menyimpan.
- **Nilai dalam bentuk lain bukan perubahan**: `'5'` untuk `5`, `1` untuk
  `true` pada boolean, waktu yang sama sebagai teks dan sebagai `DateTime`.
  `save()` lalu tidak menulis apa pun dan tidak mengubah `updated_at`.
- **`created_at` atau `updated_at` yang diisi `null`** disimpan sebagai `NULL`
  saat insert. Jangan mengisinya bila Anda ingin nilainya diisi otomatis.
- **`replicate()`** ikut menyalin relasi yang sudah dimuat, dan `deleted_at`
  pada model tanpa soft delete: `replicate(except: ['deleted_at'])`.
- **Observer `updating` yang mengembalikan semua perubahan** tidak menyisakan
  apa pun untuk ditulis: `updated_at` tetap dan `updated` tidak dipicu.
  Panggil `touch()`.
- **Di `original`, `getDirty()`, dan `getChanges()`** sebuah map bertipe
  `Map<String, dynamic>` dan list berisi map bertipe `List<Object?>`. Cast ke
  tipe yang lebih sempit melempar error; baca nilainya dengan `getAttr`.
- **`increment()` atau `decrement()` pada model tanpa key yang belum
  disimpan** melempar `StateError`. Simpan dulu modelnya.
- **Nilai yang diisi sebelum `increment()` atau `decrement()` pada kolom yang
  sama**, dan belum disimpan, ditulis oleh `save()` berikutnya dan menimpa
  penghitung di baris itu. Hapus pengisiannya, atau panggil `refresh()` lebih
  dulu, bila maksud Anda hanya menaikkan nilainya.

Tidak ada pengaturan yang mengembalikan perilaku lama. Perbedaan dengan
Laravel yang masih ada dijelaskan di [Model](orm.md).

### 3. Transaksi di dalam transaksi harus di-await
<!-- sha256:8a7bf7712924 -->

Yang terdampak: kode yang memulai `DB.transaction` di dalam transaksi lain
dan tidak menunggunya.

```bash
dartisan lint
git grep -nE 'eagerError: true|\.ignore\(\)|unawaited\(' -- '*.dart'
```

`dartisan lint` melaporkan query atau `DB.transaction` yang berdiri sendiri
sebagai statement (`unawaited_in_db_transaction`). Method Anda yang membuka
transaksi di dalamnya ditemukan oleh `dart analyze` dengan aturan
`unawaited_futures`, yang sudah aktif di proyek dari `dartisan new`. Keduanya
tidak menemukan future yang disimpan di variabel. Bila body transaksi luar
selesai lebih dulu, 1.30 meng-commit tulisan transaksi di dalamnya dan
membuang job antreannya. 1.31 me-rollback semuanya dan melempar
`StateError` yang menyebut savepoint yang masih terbuka. Await setiap
panggilan di dalamnya. Tidak ada jalan kembali: hasil yang lama adalah
transaksi setengah jadi.

### 4. Job antrean yang melewati timeout dihentikan
<!-- sha256:a7c73f50d50d -->

Yang terdampak: aplikasi yang job-nya kadang berjalan lebih lama dari
`timeout`-nya (satu menit bila job tidak menentukannya).

```sql
SELECT COUNT(*) FROM failed_jobs WHERE exception LIKE '%has timed out%';
```

Job yang melewati timeout lalu berhasil pada percobaan berikutnya tidak ada di
tabel itu; cari kata yang sama di log. Di 1.30 job seperti itu kehilangan
transaksinya, tetapi query di luar transaksi tetap menulis, berdampingan
dengan percobaan berikutnya. Sekarang query, `Cache.lock`, request `Http`,
atau dispatch berikutnya melempar `OperationCancelledException`. Query yang
sedang berjalan dihentikan, begitu juga request `Http`-nya, yang mungkin sudah
diterima pihak lain.

- Beri `timeout` yang lebih panjang untuk job yang memang butuh lebih lama.
- Bungkus pembersihan yang tetap harus berjalan setelah timeout:
  `await CancellationToken.uncancellable(() => row.delete());`
- Di MySQL dan MariaDB query itu dihentikan lewat koneksi kedua
  (`KILL QUERY`): sisihkan satu koneksi lagi di server.
- Panggilan tool MCP yang dibatalkan klien dihentikan dengan cara yang sama.

Tidak ada pengaturan yang membiarkan job seperti itu terus menulis. Untuk
request web tidak ada yang berubah kecuali Anda memintanya
(`HTTP_CANCEL_ON_TIMEOUT=enforce`), tetapi request yang melewati timeout-nya
kini meninggalkan dua peringatan di log. Variabel itu menerima `observe`
(default) dan `enforce`; nilai lain menghentikan boot.

Pembayaran yang dimulai `Payment.checkout` di dalam `DB.transaction` sudah
berjalan di gateway ketika transaksinya dibatalkan. 1.31 mencatatnya setelah
rollback dan menulis peringatan di log, tetapi pesanan Anda tidak ada. Mulai
pembayaran setelah transaksi yang menyimpan pesanannya
([Pembayaran](payments.md#menerima-pembayaran)).

### 5. Unique job dalam rolling deploy
<!-- sha256:85df9b740d99 -->

Yang terdampak: aplikasi yang di-deploy selagi versi lamanya masih berjalan,
dan punya unique job atau job dengan debounce, atau memakai
`WithoutOverlapping`.

```bash
git grep -nE 'uniqueId|debounceId|debounceFor|WithoutOverlapping|QueueLockKeys' -- '*.dart'
```

1.28 sampai 1.30 mengambil setiap lock dengan dua nama, yaitu nama dari 1.27
dan nama Laravel. 1.31 hanya memakai nama Laravel.

- **Dari 1.28, 1.29, atau 1.30**: upgrade dulu yang men-dispatch job (server
  web, scheduler), baru worker-nya. Bila tidak, instance lama bisa melewatkan
  dispatch sebuah unique job sampai satu jam.
- **Dari 1.27 atau sebelumnya**: deploy dulu rilis dari 1.28 sampai 1.30 dan
  biarkan setiap job dari versi lama selesai, termasuk yang tertunda dan yang
  diulang; atau hentikan dispatcher dan worker lama lalu kosongkan antreannya
  sebelum deploy. Bila tidak, sebuah unique job bisa berjalan dua kali.
- **Setelah kembali ke 1.30** berlaku satu jam yang sama: dispatch sekali lagi
  apa yang tidak boleh terlewat setelah satu jam itu, atau lepaskan lock-nya
  lebih dulu, di store dari `QUEUE_UNIQUE_LOCK_STORE`:
  `Cache.store('database').lock('unique:<jobName>:<uniqueId>').forceRelease()`.

### 6. Cookie session bersifat `Secure` di `https`
<!-- sha256:57283529d0ab -->

Yang terdampak: aplikasi dengan `daravel_session` yang tidak mengatur
`SESSION_SECURE_COOKIE` dan yang `APP_URL`-nya diawali `https://`. Periksa
environment servernya, bukan hanya `.env`:

```bash
grep -E '^(APP_URL|SESSION_SECURE_COOKIE)=' .env
```

Cookie session, `XSRF-TOKEN`, dan remember-me sekarang bersifat `Secure`,
jadi browser membuangnya di halaman yang dibuka lewat `http` biasa: setiap
request lalu memulai session baru dan form dijawab `419`. Situs di balik
proxy yang mengakhiri TLS tidak terdampak, karena di sana browser memakai
`https`. Layani situsnya lewat `https`, atau perbaiki `APP_URL`. Jalan
kembalinya adalah `SESSION_SECURE_COOKIE=false`; `null` kini berarti "tidak
diatur".

Selama ini `dartisan install session` menulis persis baris itu di `.env`, dan
baris itu masih berlaku. Di produksi dengan `https`, hapus baris tersebut.

### 7. Cara server start dan berhenti
<!-- sha256:643abf03a329 -->

**Jumlah isolate.** Yang terdampak: server Linux tanpa `APP_ISOLATES`, atau
dengan `auto`, yang memorinya kurang dari sekitar 2 GiB, atau yang berjalan di
container pada host cgroup v1. `auto` sekarang juga menghitung memori
mesinnya: mesin virtual dengan 8 prosesor dan 1 GiB menjalankan tiga isolate,
yang sebelumnya tujuh. `dartisan doctor` menampilkan jumlah dan alasannya, dan
server mencatat baris yang sama di log. Jalan kembalinya adalah sebuah angka:
`APP_ISOLATES=8`.

**Crash berulang.** Yang terdampak: server dengan `APP_PROCESSES` di atas 1.
Server berhenti dengan exit code 1 pada proses kelima yang keluar tak terduga
dalam satu menit, dihitung dari semua prosesnya; sebelumnya pada yang keenam.
Dengan lima proses atau lebih, satu kegagalan yang mengakhiri semuanya sudah
cukup. Selama masih ada proses lain yang melayani, server tetap
berjalan seperti di 1.30, mencatat error di log, dan menjalankan lagi proses
yang mati. `ProcessSupervisor(maxCrashesPerMinute: N)` buatan Anda menghitung
sampai N, bukan N + 1. Jalankan server di bawah sesuatu yang menyalakannya
lagi: systemd, atau container dengan restart policy.

**Store yang tidak dipakai bersama oleh prosesnya.** Yang terdampak: server
dengan `APP_PROCESSES` di atas 1 dan `CACHE_LIMITER=array` atau
`QUEUE_UNIQUE_LOCK_STORE=array`. Server itu tidak mau start: `array` adalah
nama lain dari store `memory`, yang sudah ditolak 1.30, dan setiap proses
menghitung dan mengunci sendiri-sendiri.

```bash
git grep -nE '(CACHE_LIMITER|QUEUE_UNIQUE_LOCK_STORE)(=|: *).?array'
```

Periksa juga environment servernya, karena git tidak melacak `.env` di sana.
Isi dengan `database` atau `redis`. Jalan kembalinya adalah
`APP_PROCESSES_ALLOW_UNSHARED_STATE=true`, dan setiap proses kembali
menghitung dan mengunci sendiri-sendiri.

**Apa yang berjalan saat berhenti.** Yang terdampak: kode dengan hook
`withShutdown`, atau service provider yang punya method bernama `shutdown`.

```bash
git grep -nE 'withShutdown|implements ServiceProvider|\bshutdown\(|ProcessSupervisor\(' -- '*.dart'
```

- Hook berjalan dalam urutan terbalik dari pendaftarannya, dan sebelum
  framework menutup klien mail, HTTP, dan broadcasting miliknya. Beri
  `phase: ShutdownPhase.close` pada hook yang menutup klien yang dipakai
  bagian lain.
- Hook juga berjalan saat boot gagal, jadi hook harus siap menghadapi apa yang
  tidak pernah dibuat: `(c) async => c.resolved<SearchClient>()?.close()`.
- `ServiceProvider` punya method `shutdown(Container)`, yang dipanggil
  framework. Method Anda dengan nama itu dan signature lain tidak lagi bisa
  di-compile: ganti namanya. Class yang menulis `implements ServiceProvider`
  harus menambahkan method itu, atau menulis `extends`.
- Sebuah aplikasi dilepas satu kali. Setelah `shutdown()`, atau setelah
  `serve()` yang gagal, buat aplikasi baru dan jangan memakai yang lama lagi.
- `await app.shutdown()` selagi aplikasi melayani request menunggu sampai
  semuanya dilepas. Perulangan yang ditunggu oleh `shutdown()` sebuah provider
  tidak boleh meng-await-nya: keduanya akan saling menunggu.
- Setelah sebuah sinyal, prosesnya berakhir, juga bila timer atau hook Anda
  masih berjalan: hook, provider, dan apa yang dikerjakan `main` setelah
  server bersama-sama punya waktu `SHUTDOWN_TIMEOUT` ditambah dua detik (32
  secara default). Naikkan bila milik Anda butuh lebih lama.

Tidak ada pengaturan untuk urutan yang lama. Urutan yang baru ada di
[Arsitektur](architecture.md).

### 8. Total dari query yang dikelompokkan
<!-- sha256:1d001e3a83b9 -->

Yang terdampak: kode yang memanggil `paginate()`, `count()`, `sum()`,
`avg()`, `min()`, atau `max()` pada query dengan `groupBy`, `having`, atau
union.

```bash
git grep -nE 'groupBy\(|having(Raw)?\(|\.union(All)?\(' -- '*.dart'
```

- **`paginate()`** menyebut jumlah baris yang dihasilkan query, seperti di
  Laravel. Untuk query yang dikelompokkan, dulu ia menyebut ukuran kelompok
  pertama, jadi `total`, `last_page`, dan `links` berubah dan halaman yang
  hilang kini muncul. Hapus total yang Anda koreksi sendiri.
- **`count()`, `sum()`, dan lainnya dengan `having` atau union** membaca
  baris hasil query, dengan kolom yang dipilihnya, termasuk `limit`-nya.
  `sum('orders.amount')` gagal di sana: pilih dulu apa yang dijumlahkan,
  `selectRaw('user_id, SUM(amount) AS amount')`, lalu `sum('amount')`. Dengan
  `groupBy` saja, hasilnya tetap nilai kelompok pertama.
- **MySQL dan MariaDB** menolak menghitung query seperti itu bila ia memilih
  dua kolom dengan nama yang sama, misalnya `posts.id` dan `users.id` (error
  1060). Beri alias pada salah satunya.

Tidak ada pengaturan yang mengembalikan total yang lama.

### 9. Mengubah kolom di SQLite dan PostgreSQL
<!-- sha256:503a19c3f9f5 -->

Yang terdampak: migration untuk PostgreSQL yang mengubah kolom `enumeration`
atau kolom `string` dengan `CHECK` milik Anda, dan migration untuk SQLite yang
mengubah kolom, atau menambah atau menghapus kolom unique atau foreign key.
Test yang memigrasi database dari kosong ikut menjalankan migration lama Anda,
jadi jalankan `dart test` sebelum mencari.

```bash
git grep -nEi 'create trigger|Schema\.(create|table)\(|\.change\(\)|\.unique\(\)|storedAs|foreign|constrained|drop(Column|SoftDeletes|Timestamps)\(|_check\b|add check' -- '*.dart'
```

#### PostgreSQL
<!-- sha256:ccf852a4fea3 -->

`enumeration(...).change()` kini memberlakukan daftar nilai yang baru, dan
`change()` ke tipe lain menghapus daftarnya. Sampai 1.30 constraint
`<tabel>_<kolom>_check` tetap seperti semula, dan nilai baru ditolak pada
penulisan pertama. Constraint dengan nama lain, atau yang isinya
lebih dari sebuah daftar nilai, tetap ada.

- **Daftar milik Anda tanpa nama** pada kolom `string`
  (`ADD CHECK (kind IN ('x', 'y'))`) tampak sama dengan milik Daravel, dan
  setiap `change()` pada kolom itu ke tipe selain `enumeration` kini
  menghapusnya. `migrate` lalu mencetak constraint itu beserta statement untuk
  mengembalikannya. Untuk mempertahankan daftarnya, beri constraint itu nama
  sendiri, bukan `<tabel>_<kolom>_check`, di sebuah migration **baru** yang
  tanggalnya sebelum migration yang mengubah kolomnya:

  ```sql
  ALTER TABLE posts RENAME CONSTRAINT posts_kind_check TO posts_kind_known;
  ```

  Bila perubahan itu sudah dijalankan, beri migration baru itu tanggal tepat
  sesudahnya. Di sana daftarnya bisa sudah hilang atau masih ada (1.30
  mempertahankannya), jadi tulis keduanya:

  ```sql
  ALTER TABLE posts DROP CONSTRAINT IF EXISTS posts_kind_check,
    ADD CONSTRAINT posts_kind_known CHECK (kind IN ('x', 'y'));
  ```

  Mengedit migration yang sudah dijalankan di production hanya membantu
  database baru: production tetap memakai daftar tanpa nama, dan `change()`
  berikutnya menghapusnya.
- **Migration yang memperbaikinya sendiri setelah `change()`** bisa gagal saat
  dijalankan di database baru. Setelah diubah ke `string`, constraint itu
  sudah tidak ada: tulis `DROP CONSTRAINT IF EXISTS`. Setelah daftarnya
  diubah, constraint itu sudah ada: tulis `DROP CONSTRAINT IF EXISTS` sebelum
  `ADD CONSTRAINT` Anda, atau hapus keduanya.
- **Daftar yang tidak memuat nilai milik sebuah baris** gagal dengan `23514`
  dan tidak mengubah constraint-nya. Perbaiki dulu barisnya.
- **Database yang dimigrasi oleh 1.30 atau sebelumnya** tetap memakai daftar
  lama, sedangkan yang dimigrasi dari kosong memakai daftar baru. Query ini
  menunjukkan apa yang berlaku:

  ```sql
  SELECT conrelid::regclass, conname, pg_get_constraintdef(oid)
  FROM pg_constraint WHERE contype = 'c';
  ```

#### SQLite
<!-- sha256:e4da2705b601 -->

Baris di bawah sebuah `Schema.create` tidak berlaku untuk Anda: apa yang
dibuat bersama tabelnya tidak perlu menulis ulang tabel. Di bawah
`Schema.table`, `unique()` pada kolom, foreign key yang ditambahkan atau
dihapus, `change()`, dan `storedAs()` menulis ulang tabelnya; `foreignId()`
tanpa `constrained()` tidak. SQLite tidak bisa melakukan perubahan seperti
itu di tempat, jadi Daravel menulis ulang tabelnya. 1.31 mempertahankan apa
yang dulu hilang: trigger, `CHECK`, dan `WHERE` milik index.

- **Migration yang membuat ulang trigger** setelah perubahan seperti itu gagal
  dengan "trigger already exists". Hapus statement itu, atau tulis
  `DROP TRIGGER IF EXISTS` sebelumnya.
- **Menghapus kolom yang dibaca trigger, view, atau `WHERE` atau ekspresi
  sebuah index** gagal dan menyebut objeknya. Hapus objek itu sebelum
  perubahan dan buat lagi sesudahnya. Kolom dari primary key gabungan tidak
  bisa dihapus.
- **Tabel yang ditulis ulang oleh 1.30 atau sebelumnya** sudah kehilangan
  bagian-bagian itu, dan upgrade tidak mengembalikannya. Bandingkan
  `sqlite_master` dengan migration Anda. Database yang dimigrasi dari kosong
  memilikinya lagi, jadi test yang menyimpan nilai di luar sebuah
  `enumeration` kini bisa gagal.

Tidak ada pengaturan untuk kembali.

### 10. Test, CI, dan script
<!-- sha256:dcf8f3b3d0aa -->

- **Test yang menghitung query.** Halaman pertama `paginate()` tidak
  menjalankan `COUNT(*)` bila tidak penuh, dan menjalankan `SELECT`-nya lebih
  dulu bila penuh. JSON-nya sama. Perbaiki jumlah atau urutannya di test yang
  memeriksanya, dan di driver database palsu yang menjawab berurutan:

  ```bash
  git grep -nE 'withQueryCount|captureQueries|DB\.listen' -- '*.dart'
  ```

- **Test `Cache.remember` dengan pemanggil pada saat yang sama.** Di dalam
  `DB.transaction` setiap pemanggil kini menghitung sendiri nilai yang belum
  ada, dan sebuah test `refreshDatabase` seluruhnya adalah satu transaksi:
  test itu melihat satu perhitungan untuk setiap pemanggil. Di aplikasi,
  ambil nilai yang mahal sebelum transaksinya.
  `git grep -nE 'remember(Forever)?(<.*>)?\(' -- '*.dart'` menemukan
  pemanggilannya.
- **`model:sync`** berakhir dengan exit code 1 bila tabel sebuah model tidak
  ada, juga dengan `--check`. Dulu exit code-nya 0 padahal tidak ada yang
  dibandingkan. Job CI yang menjalankannya harus `migrate` lebih dulu. Di
  SQLite, MySQL, dan MariaDB perintah itu juga menulis `DateTime?`, yang dulu
  `String?`, untuk `created_at`, `updated_at`, atau `deleted_at` tanpa cast,
  dan `--check` melaporkan model seperti itu sampai Anda menjalankan
  `model:sync` dan memperbaiki kode yang memakai teksnya.
- **`dartisan doctor`** berakhir dengan exit code 1 untuk lebih banyak
  pengaturan, semuanya pengaturan yang juga membuat `serve` tidak mau start.
  Pipeline yang menjalankannya bisa gagal padahal sebelumnya lolos:
  - dengan `APP_PROCESSES` di atas 1, `CACHE_STORE`, `CACHE_LIMITER`
    (`process` bila tidak di-set), atau `QUEUE_UNIQUE_LOCK_STORE` di store yang
    tidak dipakai bersama oleh prosesnya, kini juga tanpa `--production`;
  - `DB_DATABASE=:memory:` di SQLite dengan `SERVER_EMBED_QUEUE` atau
    `SERVER_EMBED_SCHEDULER`;
  - nama di `SERVER_EMBED_WORKERS` yang tidak didaftarkan aplikasi.

  Di host yang hanya menjalankan queue worker atau scheduler, dengan `.env`
  milik server, atur yang tidak dipakainya khusus untuk perintah itu:
  `APP_PROCESSES=1 SERVER_EMBED_WORKERS= dartisan doctor`.
- **`route:explain`** berakhir dengan exit code 2 bila aplikasi tidak bisa
  boot; 1 kini hanya berarti tidak ada route yang menjawab.
- **`daragic:export`** sudah dihapus. `route:list --json`, atau tool dari
  `dartisan mcp:serve`, menjawab pertanyaan yang sama. `dartisan upgrade`
  hanya menemukannya di file Dart, jadi cari juga di file lain:
  `git grep -n 'daragic:export'`.
- **Command Anda sendiri yang bernama `check` atau `api:breaking`** bentrok
  dengan command baru: `dartisan` berhenti dengan `Duplicate command`. Ganti
  nama command Anda di `bootstrap/commands.dart`.
- **Baris log `Database connection [...] opened.`** memerlukan
  `DB_LOG_CONNECTIONS=true`.

### 11. Klien Flutter yang digenerate ulang
<!-- sha256:d52bf74797b6 -->

Yang terdampak: aplikasi dengan klien dari `dartisan client:flutter`. Tidak
ada yang berubah sampai Anda men-generate-nya lagi. Setelah itu:

- `Page` sudah tidak ada; tulis `ApiPage`.
- Field yang memang sudah diwajibkan server kini juga wajib di klien: induk
  yang anaknya wajib, dan field dengan `present`, `accepted`, atau `declined`.
  Kode yang tidak mengirimnya dulu mendapat `422`, dan kini tidak bisa
  di-compile sampai mengirimnya. Field yang dibebaskan sebuah aturan untuk
  sebagian request (`exclude_if`, `Rules.when`) menjadi opsional dan nullable.
- Paketnya memerlukan `http` 1.5.0 atau lebih baru. Perintah itu membiarkan
  `pubspec.yaml` Anda dan memberi tahu bila versinya perlu dinaikkan.
- Class Anda yang meng-override `DaravelClient.send` atau `download` harus
  menerima `idempotencyKey` dan `retry`.

`openapi.json` yang di-commit berubah dengan cara yang sama pada
`openapi:generate` berikutnya, begitu juga skema input tool MCP; tidak ada
request yang dijawab berbeda. `dartisan api:breaking --against=<ref>`
menampilkan perbedaannya. Jalan kembalinya adalah tetap memakai klien
yang sudah ada.

### 12. JWT dari penerbit lain
<!-- sha256:73a652655655 -->

Yang terdampak: aplikasi yang JWT-nya tidak semuanya ditandatangani oleh
Daravel, tymon/jwt-auth, atau firebase/php-jwt, yang menerbitkan token dengan
`'exp': null`, atau yang punya `JwtDenylist` sendiri.

```bash
git grep -nE "JwtCodec|JwtDenylist|'(exp|nbf|iat)': null" -- '*.dart'
```

Pencarian ini tidak melihat penerbit yang Anda terima hanya lewat
`JWT_SECRET` atau `JWT_PUBLIC_KEY`: tanyakan siapa lagi yang menandatangani
dengan kunci itu. Ambil satu token dari setiap penerbit dan verifikasi dengan
1.31. Yang kini ditolak, padahal dulu diterima:

- base64 dengan `=`, `+`, atau `/`, bukan base64url tanpa padding;
- `alg` dengan huruf besar-kecil yang berbeda (`hs256`);
- `exp`, `nbf`, atau `iat` yang bernilai `null`;
- header `crit`, atau header `b64` selain `true`;
- dengan `audience`, list `aud` yang memuat sesuatu selain teks.

Tidak ada pengaturan yang menerimanya: minta penerbitnya menulis token yang
standar. Untuk token Anda sendiri yang tanpa batas waktu, tandatangani dengan
`JwtCodec.sign` dan jangan sertakan `exp`. `JwtDenylist` buatan Anda menerima
`9999-12-31T23:59:59Z` sebagai `expiresAt` untuk token tanpa `exp`, jadi
kolomnya harus bisa menyimpan tanggal itu.

### 13. `daravel_permission`: team harus sudah disimpan
<!-- sha256:d1c18b132c69 -->

Yang terdampak: aplikasi dengan role per team yang mengirim model team.

```bash
git grep -nE 'team:|setPermissionsTeamId\(' -- '*.dart'
```

Team yang belum disimpan, jadi tanpa key, melempar `ArgumentError` di
`Role.create`, `Role.findByName`, dan `Role.findById`, di pemeriksaan seperti
`hasRole(..., team:)`, dan di `setPermissionsTeamId`. Dulu itu dianggap tanpa
team. Simpan team-nya lebih dulu. Bila maksud Anda memang tanpa team, kirim
`null`, dan `global: true` ke `Role.create`. Tidak ada pengaturan untuk
kembali.

`Role.create` dan `Role.findOrCreate` melempar
`UniqueConstraintViolationException` dari database, bukan lagi
`RoleAlreadyExists`, bila sebuah index unique menolak barisnya dan tidak ada
role dengan nama itu.

### 14. Kode yang tidak lagi bisa di-compile
<!-- sha256:7c1441d74a0e -->

`dart analyze` menemukan semua ini; `dart fix --apply` memperbaiki dua yang
bertanda bintang.

| Dihapus | Pakai |
| :-- | :-- |
| `AuthManager(onWarning:)` * | tidak ada; sejak 1.28 tidak pernah dipanggil |
| `mcpRefusedCommands` * | `mcpNeverOffered` |
| `mcpProductionRefused` | `mcpProductionOnlyInTerminal`, yang menyebut lebih banyak command |
| `AuthState.token` | guard-nya (`Auth.tokenGuard(name).currentAccessToken()`, `Auth.jwtGuard(name).claims()`), atau `setToken(name, token)` dan `tokenOf(name)` |
| `DistinctRule.distinctKeyDepth` | tidak ada |
| `QueueLockKeys.legacy...`, `uniqueKeysOf`, `JobProcessor.legacyDebounceKey` | `QueueLockKeys.unique`, `overlap`, `debounce` |
| `DaragicExportCommand`, `buildDam`, `damLock`, `damSections`, `damUnsupported`, `damVersion` | tool dari `dartisan mcp:serve` |

- `currentAccessToken()` dan `claims()` mengembalikan `Future`, sedangkan
  `AuthState.token` tidak: `await` hasilnya, sehingga fungsi yang tadinya
  sinkron menjadi `async`.
- **Argumen pertama `QueueLockKeys.unique`, `overlap`, dan `debounce` adalah
  display name job itu**, yaitu nama class-nya kecuali Anda mengubahnya
  (`SendInvoice`), bukan nama job (`send-invoice`) yang diterima
  `legacyUnique`. Dengan nama job, kodenya tetap bisa di-compile, tetapi
  key-nya lain: melepasnya tidak membebaskan apa pun, dan tidak ada error
  yang memberi tahu. Berikan `job.displayName`, dan `hashed: true` untuk job
  yang mengatur `uniqueKeyHashesDisplayName`.
- `switch` atas `JwtAlgorithm` atau `JwtKey` yang menyebut semua kasus
  memerlukan satu lagi, untuk `rs256` dan `RsaJwtKey`.

### 15. Nama publik baru bisa bentrok dengan nama Anda
<!-- sha256:7d7570ce79dd -->

File yang memakai salah satu nama di bawah, dan mengimpor paketnya sekaligus
library lain yang mendeklarasikannya, tidak lagi bisa di-compile
(`ambiguous_import`): sembunyikan (`hide`) nama milik paket di file itu, atau
ganti nama milik Anda.

- `package:daravel`: `AdvisoryLock`, `AdvisoryLockingDriver`,
  `CacheTypeException`, `CacheUnreachableException`, `CancelOnTimeout`,
  `DamagedCacheEntryException`, `DatabaseObstacle`, `HttpBreakerException`,
  `IdempotentMiddleware`, `JsonWebKeySet`, `JwksVerifier`,
  `JwtKeysUnavailableException`, `LeveledHealthCheck`, `MemoryThresholds`,
  `MigrationLockException`, `RsaJwtKey`, `ServerTransport`,
  `ServerTransportExchange`, `ServerTransportInfo`, `ServerTransportListener`,
  `ServerTransportResponse`, `ServerTransportUnavailable`, `ShutdownPhase`, dan
  `secretUrlPaths`
- `package:daravel_redis`: `RedisUnavailableException`
- `package:daravel_test`: `RedisOutage`, `Storm`, dan `TestRedis`
- `package:dartisan_cli`: `ApiBreakingCommand` dan `CheckCommand`

### Yang juga perlu diketahui untuk 1.31
<!-- sha256:69b9d052610d -->

- `Retry-After` dari request yang ditolak (load shedding, antrean hashing atau
  konversi yang penuh) bernilai 1, 2, atau 3 detik, yang sebelumnya selalu 1.
- `CompressResponseMiddleware` mengirim body berukuran 1 MiB atau lebih tanpa
  kompresi bila tidak ada worker isolate yang senggang dalam 2 detik
  (`HTTP_COMPRESS_OFFLOAD_WAIT`); sebelumnya ia menunggu tanpa batas.
- `Cache.flexible` menghitung nilai yang belum ada satu kali, seperti
  `Cache.remember`, dan pemanggil di isolate lain menunggunya. Bila
  callback-nya lebih lama dari 10 detik, mereka mendapat
  `LockTimeoutException`: berikan `lockTimeout:` yang lebih panjang pada
  `Cache.store().flexible(...)`.
- Pemanggil yang bersama-sama menunggu satu `Cache.remember` atau `flexible`
  masing-masing mendapat salinan, bila store-nya menyimpan JSON (`redis`,
  `file`, `database`, `tiered`). Dulu mereka berbagi satu objek, termasuk
  perubahan padanya.
- Cast tanggal melempar `FormatException` untuk teks `infinity` dan
  `-infinity`, yang bisa disimpan timestamp PostgreSQL, seperti Carbon. Dulu
  hasilnya null.
  `SELECT COUNT(*) FROM events WHERE ends_at IN ('infinity', '-infinity')`
  menemukannya. Pakai `Cast.custom` untuk kolom itu bila Anda menginginkan
  null.
- Personal access token yang `expires_at`-nya bukan tanggal, atau
  `-infinity`, dianggap kedaluwarsa. `NULL` dan `infinity` tetap berarti
  tidak pernah.
- `timeout` dari `Concurrency.run` juga mencakup waktu start sebuah worker
  isolate.
- Dengan `APP_DEBUG=true`, `404` atau `405` yang tidak dijawab route mana pun
  punya key `solutions` di JSON-nya, dan browser mendapat halaman error;
  tidak dengan `APP_ENV=testing`, jadi test Anda melihat body yang sama.
- `HASH_QUEUE_TIMEOUT` juga mencakup waktu start sebuah isolate hashing. Nilai
  beberapa milidetik bisa menolak login-login pertama sebuah proses.
- `SIGTERM` selagi server masih boot membiarkan provider yang sedang boot
  selesai dan melepas apa yang sudah di-boot, sampai `SHUTDOWN_TIMEOUT`. Exit
  code-nya 0, yang dulu milik sinyalnya (143).
- Dengan `APP_DEBUG=true` atau `APP_ENV=testing`, atribut yang dibuang mass
  assignment disebut dalam sebuah peringatan, sekali untuk setiap model dan
  atribut.
- URL di log menampilkan lebih sedikit: URL ter-encode yang memuat secret
  menjadi `***` seluruhnya, dan webhook Slack, Discord, atau Telegram berhenti
  setelah bagian path yang dikenal.
- Server yang terus berada di atas 80% batas memori container-nya mencatat
  satu peringatan (`SERVER_MEMORY_WARN_PERCENT`, `0` untuk mematikannya).
- Worker yang memerlukan lebih dari 30 detik untuk boot kini bisa
  mendapatkannya: `SERVER_READY_TIMEOUT`. Proses dari `APP_PROCESSES` yang
  dijalankan lagi setelah crash juga mendapat waktu itu, dan dimatikan bila
  melewatinya.
- `DB.transaction` menunggu lock dari unique job yang di-push body-nya tanpa
  `await`, dan di-rollback bila store lock-nya tidak menjawab dalam 10 detik.

### Yang baru di 1.31
<!-- sha256:a588f96adcb8 -->

- `router.post('/orders', orders.store).idempotent()`: request yang dikirim
  lagi dengan `Idempotency-Key` yang sama mendapat jawaban pertama, dan
  handler-nya tidak berjalan dua kali. Klien Flutter hasil generate mengirim
  key itu dan mengulang sendiri. Core Laravel tidak punya opsi seperti ini.
  Kegagalan setelah handler mulai berjalan juga disimpan; setelah `4xx`
  request berikutnya dijalankan.
- `JwksVerifier.firebase(projectId)` dan `.google(clientId)` memeriksa ID
  token Firebase dan Google, dan `JwksVerifier` memeriksa token Auth0, Okta,
  atau Keycloak, seperti `CachedKeySet` dari firebase/php-jwt.
- `migrate` tidak memerlukan `--isolated`: lock selalu diambil, di database dan
  bukan di cache, dan rilis kedua menunggu yang pertama.
- `HTTP_CANCEL_ON_TIMEOUT=enforce` menghentikan pekerjaan request yang
  melewati timeout-nya: transaksinya di-rollback dan query-nya berakhir.
- `Http.breaker(service: 'payments')` berhenti memanggil layanan yang terus
  gagal, dan `Http.withoutRedirecting()` sama dengan milik Laravel.
- `Storm` dan `TestRedis` di `daravel_test` memainkan gangguan di dalam test
  biasa: Redis hilang, database lambat, pool habis, API yang tidak pernah
  menjawab.
- `dartisan check` menjalankan format, analisis, lint, kode hasil generate, dan
  test dalam satu perintah, seperti merangkai Pint, Larastan, dan
  `artisan test`.
- `dartisan api:breaking --against=v1` menyebut perubahan API yang merusak
  aplikasi mobile yang dibuat untuk versi lama.
- `SERVER_MEMORY_RESTART_PERCENT=90` me-restart server dengan tertib sebelum
  batas memori container mematikannya, seperti `queue:work --memory` untuk
  worker.
- `ServiceProvider.shutdown()` menghentikan apa yang dimulai `boot()`.
- `dartisan install native` menambahkan `daravel_native`, engine HTTP kedua
  yang masih eksperimental: `dart:io` tetap melayani sampai Anda mengatur
  `DARAVEL_ENGINE=native`. Baca dulu
  [batasannya](deployment.md#engine-http-native-eksperimental).

## Upgrade ke 1.30
<!-- sha256:bdc67ae8748a -->

Bagian ini untuk aplikasi yang berjalan di Daravel 1.29.x, baik berhenti di
1.30 maupun lanjut. Isinya perubahan 1.30 yang paling mungkin
menghentikan aplikasi seperti itu atau mengubah perilakunya, dari yang
paling berat, beserta apa yang perlu dilakukan untuk masing-masing; nomor
butir di dalamnya adalah nomornya sendiri. Baca butir 1 sampai 5 bagian ini
sebelum deploy: tiga yang pertama mengubah jawaban server tanpa perubahan
pada kode Anda, dan dengan sebagian pengaturan pada dua butir berikutnya
server tidak lagi bisa start. Aplikasi yang masih di 1.28 mengerjakan
[Upgrade ke 1.29](#upgrade-ke-129) di bawah lebih dulu.

`dartisan upgrade` memindahkan semua package Daravel. Bila Anda hanya
memindahkan sebagian, dari 1.29.2 atau yang lebih lama: upgrade
`daravel_mysql` bersama `daravel`, juga bila Anda tidak memakai MySQL, karena
`dartisan_cli` membutuhkannya. `daravel_mysql` 1.29.2 dan yang lebih lama
tidak bisa dikompilasi di samping `daravel` 1.30 atau yang lebih baru:

```bash
dart pub upgrade daravel daravel_mysql
```

### Sebelum deploy 1.30
<!-- sha256:6c66766871c9 -->

Perubahan perilaku default berikut sampai ke server produksi tanpa
perubahan pada kode Anda. Periksa masing-masing sebelum deploy pertama;
nomornya merujuk ke butir di bawah.

- Server tanpa `APP_ISOLATES` menjalankan satu isolate HTTP untuk setiap
  prosesor yang boleh dipakainya, yang sebelumnya hanya satu, dan cache
  tanpa `CACHE_STORE` dipakai bersama oleh isolate-isolate itu (butir 1).
- **Mesin buatan Anda di proses web lalu berjalan beberapa kali sekaligus**: bot,
  poller, consumer antrean, atau timer yang dimulai provider atau `createApp`. Empat
  isolate berarti empat mesin, dan masing-masing mengerjakan tugasnya, memasang
  order, atau mengirim pesannya. Isi `APP_ISOLATES=1` sebelum deploy, di environment
  yang benar-benar dibaca server, bukan hanya di `.env.example`
  (`git grep -nE "Timer\.periodic|Isolate\.(run|spawn)|runDetached|\.listen\(" -- lib bootstrap bin`
  menemukan sebagian besarnya; butir 1).
- Tamu yang meminta halaman di balik `auth` dikirim ke route bernama
  `login`, kecuali request-nya menyatakan mengharapkan JSON (butir 2).
- `request.ip` di balik proxy bisa berupa alamat lain, dan
  `TRUSTED_PROXIES` di environment sekarang dibaca oleh framework
  (butir 3).
- `DB_POOL_SIZE=0`, `DB_URL` dengan `sslmode` atau `pool` yang salah,
  `PULSE_STORAGE_DRIVER` selain `process` atau `database`, dan beberapa
  store untuk unique lock menghentikan boot (butir 4).
- Aplikasi di `REVERB_APPS`, atau baris `reverb_apps`, dengan batas yang
  tidak mungkin berfungsi ditolak (butir 5).
- Di container yang dibatasi pada lebih sedikit prosesor daripada
  mesinnya, lebih sedikit isolate yang meng-hash password (butir 10).
- `SIGHUP` ke server dengan `APP_PROCESSES` di atas 1 menukar
  proses-prosesnya, bukan lagi menghentikannya (butir 11).
- Server dengan beberapa isolate membuka satu koneksi tambahan ke database
  saat mengakhiri sesi worker yang dimatikan (butir 12).
- Konversi gambar yang di-upload berhenti setelah dua menit (butir 13).
- Selama Redis atau database yang menyimpan cache mati, request yang
  membawa JWT dijawab `503`
  ([Yang juga perlu diketahui](#yang-juga-perlu-diketahui-untuk-130)).

### 1. `APP_ISOLATES` dan `CACHE_STORE` punya default baru
<!-- sha256:0a7d388e71e3 -->

Yang terdampak: server yang tidak mengatur `APP_ISOLATES`, dan setiap
aplikasi yang tidak mengatur `CACHE_STORE`. Selama ini `dartisan new`
menulis `APP_ISOLATES=1` dan `CACHE_STORE=memory` di `.env`, dan proyek yang
masih memuat keduanya tidak berubah. Untuk mendapat default baru, hapus
keduanya: selama `CACHE_STORE=memory` masih ada, `auto` tetap satu isolate.

`APP_ISOLATES` yang tidak diatur atau kosong sekarang berarti `auto` untuk
server (`dartisan serve`, `bin/server`, `Application.serveWith`): server
menjalankan satu isolate HTTP untuk setiap prosesor yang boleh dipakainya,
paling banyak 8, yang sebelumnya hanya satu. Jumlahnya tetap satu dengan
SQLite, dengan store cache, antrean, session, feature flag, atau MCP yang
disimpan di memori satu isolate, dan dengan memori container yang kurang
untuk dua isolate. Baris `APP_ISOLATES=auto (the default): …`, yang ditulis
server ke log saat start dan ditampilkan `dartisan doctor`, menyebut jumlah
dan alasannya. `serve --watch` menjalankan satu isolate, dan
`serve --isolates=N` tetap menang.

Aplikasi di PostgreSQL, MySQL, atau MariaDB yang kini mendapat beberapa
isolate perlu memeriksa:

- Memori: `auto` menghitung sekitar 256 MiB untuk setiap isolate terhadap
  batas memori container. Yang dibaca hanya batas cgroup v2: di mesin tanpa
  batas, di cgroup v1, atau dengan batas pod yang tidak terlihat dari
  container, jumlahnya mengikuti prosesor. Atur `APP_ISOLATES` (atau
  `auto:2`, paling banyak dua) di sana bila memorinya terbatas.
- Koneksi database: tanpa `DB_POOL_SIZE`, semua isolate berbagi sekitar 40
  koneksi, masing-masing 5 sampai 10. `DB_POOL_SIZE` yang Anda atur, atau
  `pool` di `DB_URL`, adalah pool setiap isolate. Begitu juga
  `HASH_CONCURRENCY`: jumlah isolate hashing milik setiap isolate.
- Batas request milik server sendiri dihitung per isolate:
  `HTTP_MAX_IN_FLIGHT=40` menerima 280 request dengan tujuh isolate. Rate
  limit tetap dihitung bersama.
- State milik Anda sendiri (static, singleton) ada satu di setiap isolate, dan apa
  yang dimulai provider (timer, poller, bot) berjalan satu kali di masing-masing:
  dengan `APP_ISOLATES` tidak diisi, sampai delapan kali, yang sebelumnya sekali.
  Pertahankan `APP_ISOLATES=1`, atau pindahkan ke perintah yang berjalan sebagai
  layanan sendiri, ke scheduler, atau ke embedded worker, sebelum Anda mengizinkan
  lebih banyak.
- Saat start: aplikasi di-boot sekali di isolate utama, lalu di semua worker
  HTTP bersamaan, jadi apa yang dilakukan provider saat boot terjadi sebanyak
  itu. Worker HTTP yang belum siap dalam 30 detik menggagalkan start: pindahkan
  pekerjaan yang lama, misalnya mengisi cache, ke luar boot.
- Store milik satu isolate yang hanya dipilih di kode
  (`CacheConfig(defaultStore: 'memory')`) membuat server tetap satu isolate,
  tetapi pool-nya dihitung untuk beberapa isolate: atur `APP_ISOLATES=1` di
  sana.
- Apa yang didaftarkan `main` di luar `createApp`, misalnya callback
  otorisasi sebuah dashboard, tidak terlihat oleh worker: daftarkan di
  dalam `createApp`. Fungsi yang diberikan ke `serveWith` harus bisa
  dikirim ke isolate (top-level atau static, tidak memegang socket atau
  file terbuka).

`CACHE_STORE` yang tidak diatur sekarang berarti `process`, yang sebelumnya
`memory`: satu store untuk semua isolate dalam proses itu, yang menyimpan
10 000 entri yang terakhir dipakai (`CACHE_PROCESS_MAX_ENTRIES`;
`CACHE_MAX_ENTRIES` hanya untuk `memory`). Map atau list seperti yang
dibangun `jsonDecode` (`Map<String, dynamic>`, `List<dynamic>`) dibaca
kembali sebagai objek baru, jadi mengubahnya tidak lagi mengubah nilai di
cache. Nilai lain, misalnya `List<String>` atau objek buatan Anda, hanya
berupa salinan bila isolate-nya lebih dari satu: simpan kembali nilai yang
diubah, jangan mengandalkan salah satunya. Nilai yang tidak bisa dikirim
antar-isolate (`Response.download`, file yang terbuka, stream, closure yang
memegang salah satunya) ditolak dengan error begitu isolate-nya lebih dari
satu: simpan byte, path, atau hasilnya.

Membaca cache kini ada biayanya: map atau list seperti itu di-decode dari
JSON setiap kali dibaca, dan dengan beberapa isolate pembacaan itu bertanya
ke isolate utama, lalu melempar `CoordinatorTimeoutException` bila tidak ada
jawaban dalam satu detik. `CACHE_PROCESS_L1_TTL` (misalnya `1s`) menghemat
pertanyaan itu untuk nilai yang sering dibaca: isolate menyimpan apa yang
dibaca atau disimpannya selama itu. Map atau list tetap di-decode setiap
kali, dan nilai lain diberikan sebagai objek yang sama, jadi jangan
mengubahnya. Simpan sendiri di isolate map besar yang dibaca setiap request.

`Cache.flush()` pada store ini juga mengakhiri session yang disimpan
`daravel_mcp` di dalamnya.

Untuk mempertahankan perilaku 1.29, atur `APP_ISOLATES=1` dan
`CACHE_STORE=memory`. Upgrade `daravel_session` dan `daravel_mcp` bersama
`daravel`, seperti yang dilakukan `dartisan upgrade`
([Isolate](operations.md#isolate)).

### 2. Tamu di route `auth` dikirim ke halaman login
<!-- sha256:3199570da9a9 -->

Yang terdampak: aplikasi dengan route bernama `login`. Request tanpa user
ke route di balik `auth` dulu mendapat `401` dengan body JSON; sekarang
request itu mendapat `302` ke route tersebut, seperti di Laravel, kecuali
bila mengharapkan JSON (`Accept: application/json`, atau XHR). Klien API
yang mengirim header itu tidak melihat perubahan. Yang tidak mengirimnya
(script, `curl`, health check) mendapat redirect: kirim header itu, atau
pertahankan `401` untuk API:

```dart
.withMiddleware((m) => m.redirectGuestsTo(
      (Request r) => r.path.startsWith('/api') ? null : '/login',
    ))
```

`redirectGuestsTo((Request r) => null)` mempertahankan `401` untuk semua
request.

### 3. `request.ip` di balik proxy
<!-- sha256:057ef69838b1 -->

Yang terdampak: aplikasi di balik reverse proxy atau load balancer. Rate
limit, log, dan daftar alamat yang diizinkan mengikuti `request.ip`.

- Framework sekarang membaca `TRUSTED_PROXIES` (alamat dan rentang, atau
  `*`) dan, bila diatur, memasang `TrustProxiesMiddleware` sendiri, dengan
  header yang disebut `TRUSTED_HEADERS`. `.env` yang sudah memuat key dengan
  nama itu, misalnya yang dipakai bersama aplikasi Laravel, mulai berlaku;
  nilai yang bukan alamat, rentang, atau `*` menghentikan boot. Aplikasi
  yang memasang `TrustProxiesMiddleware` sendiri di stack global tetap
  memakai miliknya.
- **Hapus middleware buatan Anda yang membungkus `TrustProxiesMiddleware`**
  (`git grep -n "TrustProxiesMiddleware"`), atau isi `TRUSTED_HEADERS` dengan
  header yang sama seperti milik Anda. Bila `TRUSTED_PROXIES` diisi, framework
  tidak melihat yang berada di dalam class lain, jadi keduanya berjalan, dan milik
  framework menerima setiap header di `TRUSTED_HEADERS`: keempatnya (`for`,
  `proto`, `host`, `port`) bila tidak diisi, termasuk yang tidak dipakai milik Anda.
- Dengan `*` atau `trustAll: true`, hanya proxy yang terhubung langsung ke
  aplikasi yang dipercaya, seperti di Laravel (sejak 1.29.2). Di balik dua
  proxy, `request.ip` lalu berisi alamat proxy yang terluar: sebutkan
  rentang keduanya di `TRUSTED_PROXIES` untuk mendapat alamat klien.
- Hop `X-Forwarded-For` yang memuat port (`203.0.113.7:50001`) sekarang
  dibaca tanpa port-nya, dan hop yang bukan alamat (`unknown`) tidak pernah
  menjadi klien.

Lihat [Di belakang reverse proxy](operations.md#di-belakang-reverse-proxy).

### 4. Pengaturan yang sekarang menghentikan boot
<!-- sha256:e02b623ae82a -->

Masing-masing dulu diabaikan, dibaca sebagai sesuatu yang lain, atau baru
gagal kemudian:

- Pool koneksi default, bila koneksi itu PostgreSQL, MySQL, atau MariaDB,
  yang bukan bilangan bulat 1 atau lebih: `DB_POOL_SIZE=0`, atau `?pool=0`
  atau `?pool=abc` di `DB_URL`. Koneksi lain dengan pool seperti itu gagal
  saat pertama kali dipakai.
- Di `DB_URL`, `sslmode` yang bukan mode yang dikenal, dan `sslmode`,
  `sslrootcert`, `sslcert`, `sslkey`, `server_public_key`, atau
  `public_key_retrieval` yang kosong. Di MySQL, `sslmode` yang salah ketik
  dulu dibaca sebagai `require` (sebagai `verify-full` bila diawali
  `verify`) dengan peringatan saja, jadi tanpa CA sertifikatnya tidak
  diperiksa.
- `PULSE_STORAGE_DRIVER` selain `process` atau `database`. Key ini juga
  milik Laravel Pulse: `.env` yang dipakai bersama aplikasi Laravel dan
  berisi `database` sekarang mengaktifkan penyimpanan database
  `daravel_pulse`. Tambahkan `CreatePulseTables` ke migration dan
  jalankan, atau atur ke `process`. Di SQLite, `database` juga menghentikan
  boot: atur ke `process` di sana.
- Dengan beberapa isolate atau embedded queue worker,
  `QUEUE_UNIQUE_LOCK_STORE` yang nilainya dipakai bersama tetapi lock-nya
  disimpan di setiap isolate (`CacheManager.extend(lockStore: ...)`):
  arahkan lock-nya ke `process`, database, atau Redis.

`DB_URL` untuk driver yang berbeda dari driver koneksinya (URL MySQL
sementara `DB_CONNECTION` tidak diatur) tidak menghentikan boot, tetapi apa
yang tidak disebut URL, seperti port dan pengaturan TLS, sekarang diambil
dari pengaturan driver tersebut.

### 5. Pengaturan aplikasi Reverb diperiksa
<!-- sha256:075024e02012 -->

Yang terdampak: server protokol Pusher dengan beberapa aplikasi
(`REVERB_APPS`, atau `REVERB_APPS_PROVIDER=database`). Yang ditolak adalah
`max_message_size` atau `activity_timeout` di bawah 1, dan di dalam
`rate_limiting` yang aktif, `max_attempts` atau `decay_seconds` yang di
bawah 1 atau bukan bilangan bulat, juga `enabled` yang bukan boolean
(`"disabled"`). Entri `REVERB_APPS` yang memuatnya menghentikan boot. Baris
`reverb_apps` yang memuatnya ditolak saat server berjalan: kliennya ditutup
dengan `4100` dan terhubung lagi setelah baris itu diperbaiki, dan
dashboard `/reverb` menampilkannya beserta alasannya.

Batas yang ditulis sebagai teks (`"max_attempts": "90"`) dan `enabled`
bernilai `1`, `"true"`, `"yes"`, atau `"on"` sekarang berlaku seperti yang
tertulis; dulu batasnya 60 atau tetap mati. Changelog memuat query untuk
mencari baris yang perlu dilihat.

### 6. MySQL dan MariaDB: kolom biner berupa byte
<!-- sha256:561ec9078e73 -->

Yang terdampak: kode yang membaca kolom `BINARY(n)` atau `VARBINARY(n)`,
atau ekspresi dengan character set binary (`CAST(... AS BINARY)`,
`UNHEX()`), sebagai `String`. Nilainya sekarang `Uint8List`, seperti `BLOB`
selama ini: ketika dibaca sebagai teks, UUID di `BINARY(16)` kehilangan
byte yang bukan UTF-8 yang sah. Pakai byte-nya untuk UUID atau hash,
`utf8.decode(bytes)` untuk teks yang disimpan di kolom seperti itu, atau
ambil teksnya di SQL (`HEX(col)`, `BIN_TO_UUID(col)`).

### 7. SQLite: `List<int>` disimpan sebagai JSON
<!-- sha256:a7b6a7205d4f -->

Yang terdampak: kode yang menulis byte ke SQLite sebagai `List<int>` biasa.
Nilainya sekarang disimpan sebagai teks JSON (`[1,2,3]`), yang sebelumnya
menjadi BLOB. Berikan `Uint8List.fromList(list)`, seperti yang sudah
disyaratkan MySQL dan MariaDB.

Di PostgreSQL, `Uint8List` sekarang selalu dikirim sebagai `bytea`, yang
sebelumnya dikirim sebagai teks `\x...`: untuk kolom `text`, berikan
`String`.

### 8. Limit di eager load dihitung per induk
<!-- sha256:766f951cfaa0 -->

Yang terdampak: eager load yang constraint-nya memakai `limit` atau
`offset`:

```dart
await Post.query().with_({'comments': (q) => q.latest().limit(5)}).get();
```

Dulu ini memuat 5 komentar seluruhnya dan membiarkan post lain tanpa
komentar; sekarang ini memuat sampai 5 untuk setiap post, seperti Laravel,
jadi 100 post bisa membawa 500 komentar. Fitur ini memerlukan window
function: di MySQL sebelum 8.0.2, MariaDB sebelum 10.2, atau SQLite sebelum
3.25, eager load ini melempar `UnsupportedError`. Constraint seperti itu,
bila mengurutkan menurut kolom pivot atau kolom perantara, sekarang harus
menyebut tabelnya
(`role_user.created_at`) ([Limit per parent](orm.md#limit-per-parent)).

### 9. Model: increment memicu event, dan key yang diubah
<!-- sha256:949b15493e0f -->

Semua ini mengikuti Laravel:

- `increment()` dan `decrement()` pada model yang sudah ada memicu
  `updating` dan `updated`. Observer yang mengembalikan `false` dari
  `updating` membatalkan penulisan, dan observer yang meng-increment model
  yang diamatinya dari salah satu event itu memanggil dirinya sendiri tanpa
  henti: jalankan increment itu di `model.withoutEvents(() =>
  model.increment('hits'))`.
- Kolom lain yang diberikan ke `increment()` tetap dirty sesudahnya, jadi
  `save()` berikutnya menulisnya lagi, dan
  `increment('hits', 1, {'id': newId})` melempar error.
- Sesudahnya `getChanges()` berisi apa yang ditulis increment itu (`views`),
  bukan lagi kolom dari `save()` sebelumnya: baca kolom itu lebih dulu.
- Model yang key-nya diubah disimpan, dihapus, dan dimuat ulang menurut key
  saat model itu dibaca. Kode yang mengubah key model yang sudah dimuat
  untuk menulis ke baris lain harus memuat baris itu.
- Setelah `delete()` pada model dengan soft delete, perubahan lain yang
  belum disimpan tetap dirty, dan `restore()` menulisnya.

### 10. Lebih sedikit isolate di container dengan batas CPU
<!-- sha256:ffdc5610008a -->

Yang terdampak: server di Linux yang container-nya boleh memakai lebih
sedikit prosesor daripada yang dimiliki mesin. Default yang dulu menghitung
prosesor mesin sekarang mengikuti batas itu: dengan 2 dari 48 prosesor,
`HASH_CONCURRENCY` turun dari 11 ke 2 dan `REVERB_SERVER_ISOLATES` dari 48
ke 2. Lonjakan login lalu menunggu lebih lama, dan bila `HASH_QUEUE` yang
kecil sudah penuh, login mendapat `503`. Angka yang Anda atur tetap
berlaku.

`reverb:start` menjalankan sedikitnya dua isolate secara default, juga di
satu prosesor. Dengan `QUEUE_CONNECTION=memory`,
`QUEUE_UNIQUE_LOCK_STORE=memory`, atau SQLite in-memory, command itu menolak
start dengan dua isolate: beri `--isolates=1`.

### 11. `APP_PROCESSES`: `SIGHUP` menukar proses, di bank port kedua
<!-- sha256:71d9dc695c47 -->

Yang terdampak: server dengan `APP_PROCESSES` di atas 1. `SIGHUP`
menjalankan rilis yang sekarang ada di path tempat server dijalankan, lalu
berpindah ke sana tanpa menolak satu request pun
([Berganti ke rilis baru](deployment.md#berganti-ke-rilis-baru)). Ini
berfungsi dari server yang sudah menjalankan 1.30: `SIGHUP` masih
menghentikan server 1.29, jadi deploy yang membawa 1.30 itu sendiri
memerlukan restart.

- Script yang menghentikan server seperti itu dengan `SIGHUP`, tanpa
  terminal (systemd, container), harus mengirim `SIGTERM`.
- Biarkan port `APP_PORT + N` sampai `APP_PORT + 2N - 1` juga kosong, dan
  sebutkan di proxy. Sampai pertukaran pertama, tidak ada yang mendengarkan
  di sana.
- `/up/ready` harus menjawab tanpa autentikasi di alamat yang di-bind
  server, dan route buatan Anda sendiri di path itu harus mengirim balik
  header request `x-daravel-process-token`: tanpa itu setiap pertukaran
  dibatalkan.

### 12. Sesi worker yang dimatikan
<!-- sha256:02ba10c5de61 -->

Yang terdampak: server dengan beberapa isolate HTTP di PostgreSQL, MySQL,
atau MariaDB. Saat supervisor mematikan worker, atau worker crash,
supervisor sekarang mengakhiri sesi database yang ditinggalkannya; dulu row
lock sesi itu bertahan sampai proses berakhir. Untuk itu supervisor membuka
satu koneksi sendiri: sisihkan satu koneksi lagi dalam batas database. Di
MySQL dan MariaDB ini memerlukan `performance_schema`, yang secara default
mati di MariaDB: tanpanya sesi itu dibiarkan, dengan peringatan di log. Di
balik ProxySQL, MaxScale, atau PgBouncer dalam mode transaction atau
statement, atur `DB_TERMINATE_ORPHANED_SESSIONS=false`, karena id sesi di
sana bisa menjadi milik klien lain.

`application_name` setiap koneksi PostgreSQL, juga dari command atau server
dengan satu isolate, sekarang berakhir dengan sebuah tag
(`daravel #1f2e3d4c5b6a`): dashboard atau query yang membandingkan nama
utuhnya sebaiknya membandingkan awalnya.

### 13. `daravel_medialibrary`: konversi berhenti setelah dua menit
<!-- sha256:02f19e3d2e4d -->

`MEDIA_CONVERSION_TIMEOUT` bernilai 120 detik bila tidak diatur, yang
sebelumnya tanpa batas. Lewat dari itu konversi sebuah media gagal dengan
`TimeoutException`; file aslinya tetap tersimpan. Waktunya dihitung sejak
media itu mendapat giliran, tidak lagi termasuk menunggu giliran, yang
dibatasi `MEDIA_CONVERSION_MAX_QUEUE`. `0` mematikan batas ini.

Gambar dengan sisi lebih panjang dari 65 535 piksel tidak mendapat
konversi, apa pun nilai `MEDIA_MAX_IMAGE_PIXELS`. Begitu juga JPEG progresif
yang seluruh scan-nya mencakup lebih dari 16 kali `MEDIA_MAX_IMAGE_PIXELS`
piksel ([Batas](medialibrary.md#batas)).

### 14. Upload dan import: file Office lama punya tipe
<!-- sha256:2f6ddad7e9ca -->

Upload `.xls`, `.doc`, atau `.ppt` dulu bertipe `application/octet-stream`;
sekarang masing-masing punya tipe sendiri. `mimes:xls` menerima file itu,
seperti di Laravel, dan `mimetypes:application/octet-stream` tidak lagi
menerimanya.

`daravel_excel` membaca workbook `.xls`. Kode yang menangkap
`UnsupportedSpreadsheetFormatException` untuk meminta `.xlsx` tidak lagi
mendapatkannya untuk file itu, kecuali untuk workbook Excel 5.0/95 atau
yang diproteksi password; untuk tetap menolaknya, jangan sebut `xls`
di `mimes`.

### 15. Validasi: key yang memuat titik
<!-- sha256:f96389d1d15c -->

Titik di dalam key input adalah bagian dari key itu, bukan lagi tingkat.
`in_array:a.b` hanya membaca key `b` milik `a`. Parameter yang dimaksudkan
untuk key yang tertulis `a.x` memerlukan `*` sebagai ganti titiknya
(`in_array:a*x`), seperti di Laravel. Aturan pada `items.*.role` sekarang
juga berjalan untuk item yang key-nya `a.b`, yang dulu dilewati, dan
melaporkannya sebagai `items.a.b.role`.

### 16. Kode yang tidak lagi bisa di-compile
<!-- sha256:566a1ac7797c -->

- `ExcelType` punya nilai baru `xls` dan `JwtAlgorithm` nilai `es256`, dan
  `JwtKey` punya subtipe baru `Es256JwtKey`: `switch` yang menyebut semua
  kasus memerlukan satu lagi, atau sebuah default.
- `HttpException` punya method `render(Request)`, dan `DaravelCommand`
  punya `ask`, `secret`, `confirm`, dan `choice`: subclass yang
  mendeklarasikan anggota dengan salah satu nama ini dan signature yang
  berbeda harus menggantinya.
- Driver database buatan Anda yang mengimplementasikan
  `SessionTerminatingDriver` harus menerima parameter bernama `proceed` di
  `terminateSession`.

Yang berikut tetap bisa di-compile tetapi perilakunya berbeda:

- Set di `PermissionRegistrar.accessOf` tidak bisa lagi diubah: salin dulu
  (`{...access.roles}`).
- Di `daravel_redis`, `subscribe()` pada klien yang sudah ditutup melempar
  error, dan koneksi dari `RedisNodeClient.connect()` ditutup bersama
  kliennya.

### 17. Nama publik baru bisa bentrok dengan nama Anda
<!-- sha256:0567b8bd90c9 -->

1.30 menambah nama publik ke `package:daravel` dan paket-paket lain. Di
antara nama di `package:daravel` ada `Solution`, `SourceLocator`,
`LiveDoctor`, `RecentErrors`, `CacheEvent`, `CacheHit`, `CacheMissed`,
`CacheStats`, `PoolUsage`, `MetricSeries`, `RouteOutcome`, `RouteCandidate`,
`TransactionFailure`, `ServerSizing`, `Swapped`, `WorkerSessions`,
`StrictReadCacheStore`, `ReplacingCacheStore`, dan `redactUrl`; di
`package:daravel_session` ada `ReplacingSessionHandler`; di
`package:daravel_excel` ada `CellStyle`, `BorderStyle`,
`HorizontalAlignment`, `VerticalAlignment`, dan `XlsReader`; dan di
`package:daravel_test` ada `dartisan` dan `CommandResult`. File yang memakai
salah satu nama ini, dan mengimpor paket itu sekaligus library lain yang
mendeklarasikannya, tidak lagi bisa di-compile di situ (`ambiguous_import`):
sembunyikan (`hide`) nama milik paket di file itu atau ganti nama milik Anda.
Changelog mencantumkan setiap nama baru di bawah "Upgrading can change what
an application sees" ([Versioning](releases.md#versioning)).

### Yang juga perlu diketahui untuk 1.30
<!-- sha256:b49234b23ef5 -->

- Selama cache store yang menyimpan denylist JWT tidak bisa dibaca, request
  yang membawa JWT yang sah dijawab `503 Service Unavailable` di tempat
  user-nya ditanyakan, dengan store mana pun. Cache store buatan Anda yang
  membungkus store `redis`, `tiered`, atau `file` harus mengimplementasikan
  `StrictReadCacheStore` dan meneruskan `getStrict` dan `manyStrict`
  ([Autentikasi](auth.md#jwt)).
- Di MySQL dan MariaDB, `DB.transaction` yang callback-nya menangkap deadlock
  lalu melanjutkan kini gagal dengan error itu, atau dijalankan ulang dengan
  `attempts:`. Dulu ia selesai seperti biasa, padahal server sudah
  membatalkan semua yang ditulis sebelum deadlock. Tangkap error-nya di luar
  `DB.transaction`, bukan di dalamnya. Perintah ini menyebut file yang punya
  transaksi dan `catch`; periksa apakah `catch` itu ada di dalam
  callback-nya, juga `catch` tanpa tipe atau `on Exception`:

  ```bash
  git grep -lE --all-match -e 'transaction(<.*>)?\(' -e 'catch|on [A-Za-z]*(Exception|Error|Object)' -- '*.dart'
  ```

- `daravel_session` dengan `SESSION_DRIVER=database` menulis sesi tanpa
  mencari barisnya lebih dulu: dengan `INSERT ... ON CONFLICT` di PostgreSQL
  dan SQLite; di MySQL dan MariaDB baris disisipkan dan, kalau sudah ada,
  diperbarui berdasarkan `id`. Jadi `sessions.id` harus primary key atau unik,
  seperti di migration Laravel.
- Di Linux yang tidak mengenal perintah lock `F_OFD_SETLK` (beberapa
  sandbox, misalnya gVisor lama), store cache `file` dan server 1.29 atau
  yang lebih lama di direktori yang sama tidak saling melihat lock-nya:
  hentikan server lama sebelum menjalankan yang baru.
- `guard.logout()` mengganti `session.id`: apa pun yang Anda simpan di tempat
  lain dengan id itu harus ikut dipindahkan. `Session(id: x)` mendapat id
  lain saat `start()` bila store tidak punya sesi `x`: baca `session.id`
  sesudahnya.
- Session handler atau cache store buatan Anda tetap bekerja, dengan satu
  pembacaan tambahan sebelum sesi disimpan. `ReplacingSessionHandler` dan
  `ReplacingCacheStore` melakukannya dalam satu langkah.
- Aplikasi Laravel di session store yang sama sebaiknya memanggil
  `$request->session()->invalidate()` setelah `Auth::logout()`, seperti di
  panduan Laravel. Dalam rolling deploy, sesi mengikuti aturan 1.30 setelah
  semua server menjalankannya.
- `Response.back(previous:)` hanya mengikuti path di situs ini, dengan `/` di
  depannya, atau URL dari origin yang sama.
- Request dengan lebih dari satu baris `Host`, meski isinya sama, dijawab
  `400`.
- `Schema.getColumns` di PostgreSQL memberi tipe kolom time atau timestamp
  beserta presisinya: `timestamp(0) without time zone`. Kode yang
  membandingkan tipenya sebaiknya membandingkan awalnya.
- `Http.retryOnConnectionOr5xx` dan `Http.retryOnConnectionOnly` tidak lagi
  mengirim ulang `POST` setelah kegagalan koneksi yang mungkin sudah sampai
  ke server. Kegagalan sebelum koneksi terbuka tetap dicoba lagi seperti
  sebelumnya.
- `CompressResponseMiddleware` mengompresi body 1 MiB atau lebih di worker
  isolate. `offloadAbove: null` mempertahankan semua body di event loop.
- `daravel_permission`: `Role.delete()` dan `Permission.delete()`
  mempertahankan penugasannya bila observer membatalkan penghapusan.
- `migrate:fresh` menghapus tabel yang dulu ditinggalkannya: di PostgreSQL
  tabel yang namanya diawali `pg`, seperti `pg_orders`, dan di SQLite yang
  diawali `sqlite` dan satu huruf lagi, seperti `sqlitedata`.
- `DaravelUri.withQuery` meng-escape `!`, `*`, `'`, `(`, dan `)` di query,
  seperti PHP: test yang membandingkan URL seperti itu memerlukan bentuk
  escape-nya.
- `dartisan horizon --dashboard` mengambil batas request-nya dari
  environment seperti `serve`. Nilai yang ditolak `serve` sekarang
  menghentikannya.
- `dartisan lint` melaporkan model di subfolder `lib/app/models` yang tidak
  disebut `bootstrap/models.dart`.
- `dartisan mcp:install`, bila dijalankan lagi, mendaftarkan launcher yang
  menjalankan CLI hasil compile: commit `tool/dartisan_mcp.dart` yang
  ditulisnya ([MCP](dartisan.md#agen-ai-coding-mcp)).
- ES256 baru tersedia untuk JWT (`JWT_ALGO=ES256`). Menandatangani claim
  yang sama dua kali memberi dua token yang sama-sama sah: test
  membandingkan claim, bukan token.

## Upgrade ke 1.29
<!-- sha256:5a7ffeb71966 -->

Bagian ini untuk aplikasi yang berjalan di Daravel 1.28.x, baik berhenti di
1.29 maupun lanjut ke rilis berikutnya. Isinya perubahan 1.29 yang paling mungkin
menghentikan aplikasi seperti itu atau mengubah perilakunya, dari yang
paling berat, beserta apa yang perlu dilakukan untuk masing-masing; nomor
butir di dalamnya adalah nomornya sendiri. Baca butir 1 dan 2 bagian ini
sebelum deploy, karena server yang tidak memenuhinya tidak lagi bisa start.
Aplikasi yang masih di 1.27 mengerjakan [Upgrade ke 1.28](#upgrade-ke-128)
di bawah lebih dulu.

### Sebelum deploy 1.29
<!-- sha256:6eb31ef82a98 -->

Perubahan perilaku default berikut sampai ke server produksi, atau ke
test-nya, tanpa perubahan pada kode Anda. Periksa masing-masing sebelum
deploy pertama; nomornya merujuk ke butir-butir di bawah.

- `APP_KEY`: server produksi tanpa `APP_KEY` tidak lagi bisa start
  (butir 1).
- Guard JWT HS256 yang secret-nya placeholder byte nol tidak lagi bisa
  boot (butir 2).
- Load shedding aktif di produksi: worker yang event loop-nya tertinggal
  lebih dari 500 ms, atau yang query-nya menunggu koneksi database dari pool
  selama itu, menjawab `503` dengan `Retry-After: 1`. Bila
  Anda mengatur sebuah batas di `HTTP_MAX_QUEUE_DELAY`, seperti
  `.env.example` dari `dartisan new` (`200ms`), batas itu tetap berlaku dan
  sekarang juga menghitung lama menunggu koneksi. `0` atau `off` tetap
  mematikannya; nilai kosong sekarang berarti 500 ms (butir 3).
- Tiap worker membatasi jumlah handler yang berjalan sekaligus selama
  handler-handler itu mengantre untuk koneksi pool PostgreSQL atau MySQL
  yang sibuk (`HTTP_MAX_CONCURRENCY`, baru di 1.29, bernilai `auto`). Worker
  lalu menjawab lebih banyak request per detik, tetapi request yang tidak
  menjalankan query ikut menunggu di antrean yang sama, dan lama menunggu
  itu tidak terlihat di `http_request_duration_seconds` maupun
  `http_requests_in_flight`: periksa alert dan autoscaling yang memakai
  keduanya. Atur ke `0` untuk mempertahankan perilaku 1.28
  ([Yang juga perlu diketahui](#yang-juga-perlu-diketahui-untuk-129)).
- Group middleware `web` dan `api`, bila aplikasi mendaftarkannya,
  berjalan di setiap route `withRouting(web:)` dan `withRouting(api:)`,
  kecuali route web sudah menyebut group `web` atau middleware-nya sendiri
  (butir 4).
- `dartisan doctor --production` keluar dengan kode 1 untuk aplikasi dengan
  session dan `APP_URL` `https` yang `SESSION_SECURE_COOKIE`-nya bukan
  `true` (butir 5).
- `whereLike(..., caseSensitive: true)` sekarang membedakan huruf besar
  dan kecil di SQLite, MySQL, dan MariaDB (butir 12).
- Test yang `env`-nya mengatur `DB_CONNECTION` dan `DB_DATABASE` sekarang
  terhubung ke server itu, bukan lagi ke SQLite in-memory (butir 15).
- Server yang diminta berhenti menunggu request-nya, paling lama
  `SHUTDOWN_TIMEOUT` (30 detik): beri yang menghentikannya grace period
  lebih panjang
  ([Yang juga perlu diketahui](#yang-juga-perlu-diketahui-untuk-129)).
- `daravel_teobiefy` mengirim frame zstd terkompresi;
  `TEOBIEFY_ZSTD=stored` mengembalikan frame 1.28
  ([Yang juga perlu diketahui](#yang-juga-perlu-diketahui-untuk-129)).

### 1. Server produksi wajib punya `APP_KEY`
<!-- sha256:df99e0a6517a -->

Yang terdampak: server yang berjalan dengan `APP_ENV=production`, yang juga
menjadi default bila `APP_ENV` tidak di-set, dan yang `APP_KEY`-nya kosong
atau tidak ada. Server seperti itu tidak lagi bisa start: server gagal,
sebelum mem-bind port-nya, dengan `ConfigException` yang menyebut
`APP_KEY`. Begitu juga `horizon --dashboard` dan `reverb:start` dengan
`REVERB_SERVER_AUTH=local`. Set `APP_KEY` sebelum upgrade, dengan
`dartisan key:generate` atau di environment container. Ini termasuk smoke
test, health check, dan job CI yang menjalankan build produksi
(`bin/server` dengan `APP_ENV=production` atau tanpa `APP_ENV`): beri
semuanya key untuk test. Command yang tidak melayani request tidak
terdampak.

Key yang seluruhnya byte nol (`base64:AAAA...A=`, sebuah placeholder) juga
bukan key: dengan key itu aplikasi sekarang menolak setiap signed URL,
termasuk yang dibuatnya sendiri, dan menulis peringatan saat boot. Ganti
dengan key yang sebenarnya (`dartisan key:generate --force`, karena
placeholder itu terhitung sebagai key yang sudah di-set), dan simpan key
lama di `APP_PREVIOUS_KEYS` selama `Crypt` masih harus mendekripsi apa yang
dulu dienkripsinya. Signed URL melewati key itu di sana, dan setiap boot
menulis peringatan untuk entri itu sampai Anda menghapusnya.

### 2. Secret JWT HS256: tidak boleh placeholder byte nol
<!-- sha256:05fb1e29fe2e -->

Yang terdampak: aplikasi dengan guard JWT HS256 yang secret-nya
(`JWT_SECRET`, atau `APP_KEY` bila itu tidak ada) seluruhnya byte nol, atau
tersisa kurang dari 16 byte setelah byte nol di ujungnya dibuang. Aplikasi
seperti itu tidak lagi bisa boot: pendaftaran guard melempar
`ConfigException` yang mengatakannya, dan tidak ada pengaturan untuk
mematikan pemeriksaan ini, karena siapa pun bisa menandatangani token yang
diterima guard seperti itu. Set secret yang sebenarnya: bila guard
menandatangani dengan `APP_KEY`, jalankan `dartisan key:generate --force`,
yang mengganti placeholder itu; bila dengan `JWT_SECRET`, set nilai baru
([JWT](auth.md#jwt)). Token yang ditandatangani dengan secret lama ditolak.
Ini termasuk test suite yang boot dengan placeholder byte nol sebagai
`APP_KEY` dan mendaftarkan guard JWT: beri test itu key hasil generate
(`dartisan key:generate --show` mencetaknya tanpa menulisnya).

Saat merotasi `APP_KEY` yang dipakai guard JWT untuk menandatangani,
cantumkan key lama di `JWT_PREVIOUS_SECRETS` yang baru, selain di
`APP_PREVIOUS_KEYS`: `APP_PREVIOUS_KEYS` tidak dibaca untuk JWT, jadi tanpa
itu setiap JWT yang ditandatangani sebelumnya ditolak, seperti di 1.28.
Lihat [Merotasi secret HS256](auth.md#merotasi-secret-hs256).

### 3. Load shedding aktif di produksi
<!-- sha256:43acc6274ee8 -->

Yang terdampak: server produksi yang tidak men-set `HTTP_MAX_QUEUE_DELAY`.
Server itu sekarang menjawab `503` dengan `Retry-After: 1` selama event
loop sebuah worker tertinggal lebih dari 500 ms, atau selama query-nya
terus menunggu lebih dari 500 ms untuk koneksi database dari pool; dulu
server menerima setiap request dan menjawabnya makin lama makin lambat.
Worker yang berada di bawah batas itu berperilaku seperti sebelumnya. Untuk
mempertahankan perilaku lama, set `HTTP_MAX_QUEUE_DELAY=0` (atau `off`,
atau `serve --max-queue-delay=0`); untuk memilih batas lain, set nilainya.

Aplikasi yang sudah men-set `HTTP_MAX_QUEUE_DELAY` sekarang juga menolak
request selama query-nya terus menunggu lebih lama dari nilai itu untuk
koneksi dari pool. Itu termasuk `200ms`, yang ditulis `dartisan new` ke
`.env.example` sampai rilis ini dan yang, pada lonjakan beban sebuah
benchmark, menolak request sementara nilai default tidak menolak satu pun:
set `500ms`, atau hapus barisnya untuk mendapat nilai default.
`dartisan upgrade` menyebut setiap file `.env` yang men-set kurang dari
500 ms, dan `dartisan doctor` mencatatnya di produksi.
`HTTP_MAX_QUEUE_DELAY=` (kosong) di produksi sekarang berarti default
500 ms; dulu berarti tanpa batas. `/metrics` tidak pernah ditolak selama
`METRICS_ENABLED` aktif. Lihat
[Load shedding](deployment.md#load-shedding).

### 4. Group `web` dan `api` berjalan di route file-nya
<!-- sha256:c9a08f98df5b -->

`withRouting(web:)` sekarang memutuskan apakah route web menjalankan group
middleware `web`, bila aplikasi sudah mendaftarkannya, seperti yang
dilakukan `withSession()` dari `daravel_session`. Bila `webMiddleware:`
tidak diberikan, keputusannya diambil setelah semua route terdaftar:

- Bila tidak ada route web yang menjalankan sendiri middleware dari group
  itu, setiap route web dipasang di group itu, seperti `routes/web.php` di
  Laravel. Sebuah route menjalankannya bila menyebut `'web'`, group milik
  aplikasi yang memuatnya, alias dari group itu dengan parameter yang sama
  (`'session'`; `'throttle:60,1'`, bukan `'throttle:30,1'`), atau instance
  yang dijalankan group itu atau yang sama dengannya (`const
  StartSessionMiddleware()` yang didaftarkan `withSession()`, bila ditulis
  lagi, adalah instance yang sama; `StartSessionMiddleware(lottery: ...)`
  miliknya sendiri bukan), dan tidak mengeluarkannya dengan
  `withoutMiddleware`: aturan yang sama dengan yang membuat sebuah route
  menjalankan setiap middleware sekali. Group `web` tanpa middleware
  dihitung bila sebuah route menyebutnya, langsung atau lewat group-nya.
  Route tanpa method, yang tidak pernah berjalan, tidak dihitung.
- Bila ada, aplikasi itu sudah memilih per group route apa yang dijalankan,
  seperti sebelum 1.29: tidak ada route web yang dipasang di group itu
  (satu route yang menyebutnya memutuskan untuk semua), setiap route
  menjalankan apa yang disebutnya, dan boot mencatat notice yang menyebut
  salah satu route tersebut. `webMiddleware: const []` mempertahankannya
  tanpa notice.
- `webMiddleware:` yang memutuskan sebagai gantinya: `const []` tidak
  memasang satu pun, dan `['web']` memasang setiap route web di group itu
  apa pun yang disebutnya, seperti 1.29.0-rc.1 sampai rc.3.

Route yang dipasang di group itu dan tidak menyebutnya sekarang
menjalankannya: route itu mendapat session dan cookie-nya, cookie
`XSRF-TOKEN`, enkripsi cookie (cookie yang di-set route dienkripsi, dan
cookie request yang tidak bisa didekripsi dibuang), dan pemeriksaan CSRF,
sehingga `POST`, `PUT`, `PATCH`, atau `DELETE` tanpa token session dijawab
`419`. Route yang dipanggil tanpa session, misalnya webhook di bawah
`web:`, tetap berfungsi dengan `.withoutMiddleware(['csrf'])` pada route
itu, dengan `withSession(csrfExcept: ['webhooks/*'])`, atau dengan
memindahkannya ke `api:` atau `then:`. Route WebSocket (`router.ws`) yang
dipasang di group itu juga menjalankannya; route untuk client tanpa session
tempatnya di `then:`, atau mengeluarkan group itu dengan
`.withoutMiddleware(['web'])`.

Route yang membaca session tanpa menyimpannya, misalnya poll lewat
middleware session read-only milik aplikasi, sekarang juga menjalankan
middleware session dari group itu, yang menyimpan session di akhir setiap
request, seperti `StartSession` di Laravel. Poll yang membaca session
sebelum logout lalu menyimpannya sesudahnya bisa menghidupkan lagi session
lama: bila browser menerima cookie session dari poll sesudah cookie dari
logout, pengguna bisa login lagi. Keluarkan session dari group itu pada
route `GET` seperti itu dengan `.withoutMiddleware(['session', 'csrf'])`
(cookie-nya tetap dienkripsi; bila hanya `'session'` yang dikeluarkan,
`VerifyCsrfTokenMiddleware` melempar `StateError`, bahkan pada `GET`),
atau pasang route itu di `then:` dengan middleware yang disebutnya.

Dengan `webMiddleware: ['web']`, route yang juga menyebut group itu atau
middleware-nya menjalankan masing-masing sekali:

- `VerifyCsrfTokenMiddleware(except: [...])` yang dipasang sendiri pada
  sebuah route tidak lagi mengecualikannya, karena pemeriksaan dari group
  berjalan lebih dulu: pakai salah satu cara di atas.
- `StartSessionMiddleware` atau `EncryptCookiesMiddleware` yang dipasang
  sendiri pada sebuah route berjalan di dalam yang dari group dan hanya
  memanggil lapisan berikutnya: session dan cookie berfungsi seperti
  sebelumnya, tetapi opsi dari yang di dalam (`lottery` GC-nya, `except`
  cookie-nya) tidak berlaku. Cookie yang harus tetap tidak terenkripsi
  ditulis di `withSession(cookiesExcept: [...])`.
- Group menjadi middleware terluar dari route-routenya, dan sebuah
  middleware berjalan di tempat pertama kali disebut: middleware yang
  ditulis sebelum `'web'` di
  `router.group(routes, middleware: ['x', 'web'])` berjalan setelah session
  dibaca dan CSRF diperiksa, seperti di Laravel, kecuali prioritas
  middleware mengurutkannya lain. Agar tetap pertama, tulis di
  `webMiddleware: ['x', 'web']` (di sini pun prioritas didahulukan).

Aplikasi yang mendaftarkan group `api`
(`middleware.group('api', [...])`) sekarang menjalankannya di setiap route
`withRouting(api:)`, juga di route yang tidak menyebutnya: `throttle` atau
`auth` di dalam group itu sekarang berlaku untuk setiap route api, dan
`dartisan route:list`, `dartisan openapi:generate`, serta
`dartisan client:flutter` membaca group itu pada tiap route tersebut. Route
yang tidak boleh menjalankan group itu mengeluarkannya dengan
`.withoutMiddleware(['api'])` atau pindah ke `then:`;
`withRouting(apiMiddleware: const [])` mengeluarkan setiap route api dari
group itu. Starter mendaftarkan group `api` yang kosong, jadi route-nya
menjalankan apa yang dijalankannya sebelumnya.

Pada route mana pun, middleware yang disebut dua kali (di group luar dan
sekali lagi di route, atau di dua group) dulu berjalan dua kali dan
sekarang sekali: `'throttle:60,1'` yang disebut dua kali menghitung sebuah
request satu kali terhadap batasnya.

Di test, `POST` tanpa token CSRF ke route web yang dipasang di group itu
sekarang mendapat `419`:
pakai `client.browser()` dari `daravel_test` dan `GET` sebuah halaman lebih
dulu, atau kirim `_token` atau `X-CSRF-TOKEN`
([Route web](testing.md#route-web-cookie-session-dan-csrf)). `testEnv()`
dan `bootTestApp` sekarang men-set `SESSION_DRIVER=array`. Dengan
`withSession()` dan driver session database, yang merupakan default, test
route web yang boot tanpa `testEnv()` atau `bootTestApp` dan tanpa tabel
`sessions` gagal dengan `no such table: sessions`: set
`SESSION_DRIVER=array` di environment test itu, atau jalankan migration
`CreateSessionsTable`.

### 5. `SESSION_SECURE_COOKIE` dengan `APP_URL` `https`
<!-- sha256:330b55530f64 -->

Yang terdampak: aplikasi dengan `withSession()` dan `APP_URL` `https` yang
`SESSION_SECURE_COOKIE`-nya bukan `true`; `dartisan install session`
menulis `SESSION_SECURE_COOKIE=false`. Aplikasi itu sekarang mendapat
peringatan saat boot di produksi, dan `dartisan doctor --production`, yang
dijalankan deployment sebagai gerbang, keluar dengan kode 1 karenanya. Set
`SESSION_SECURE_COOKIE=true` sebelum upgrade.

### 6. `Config.get('app')` memuat key aplikasi
<!-- sha256:e8c8d69dae39 -->

`Config.get('app.key')`, `Config.get('app.previous_keys')`,
`Config.get('app')`, dan `AppConfig.toMap()` sekarang memuat key aplikasi
apa adanya; dulu `app.key` tidak ada. Kode yang me-log, mengembalikan, atau
menserialisasi `Config.get('app')` atau `AppConfig.toMap()` sekarang
menuliskan key itu, dan `LOG_REDACT` default tidak cocok dengan `key`
maupun `previous_keys`: keluarkan key dari keluaran tersebut. Kode yang
membaca `Config.get('app.key', fallback)` dulu selalu mendapat fallback dan
sekarang mendapat key yang sebenarnya, jadi apa yang dulu dihitungnya
dengan fallback, misalnya sebuah HMAC, sekarang hasilnya berbeda.

### 7. Signed URL selama rolling deploy
<!-- sha256:7d239bb26f37 -->

`signature` dari signed URL baru berbeda dengan yang dihitung 1.28 untuk
URL yang sama. URL yang ditandatangani 1.28 tetap terverifikasi di 1.29,
tetapi server yang masih di 1.28, selama rolling deploy atau setelah
rollback, menjawab `403` untuk URL yang ditandatangani 1.29: set
`SIGNED_URL_DECODED_KEY=true` sampai setiap server menjalankan 1.29, lalu
hapus. Test yang membandingkan signed URL dengan string tetap perlu nilai
barunya.

URL yang ditandatangani dengan key yang sekarang tercantum di
`APP_PREVIOUS_KEYS` terverifikasi lagi; dulu dijawab `403`. Untuk mencabut
semua signed URL yang beredar dengan merotasi `APP_KEY`, jangan cantumkan
key lama di `APP_PREVIOUS_KEYS`, yang juga membuat `Crypt` berhenti
mendekripsi dengan key itu. Lihat [Signed URL](routing.md#signed-url).

### 8. Request dengan dua cara framing dijawab `400`
<!-- sha256:d7abca9e99fa -->

Client yang mengirim `Transfer-Encoding: chunked` bersama `Content-Length`,
atau menyebut `chunked` dua kali, sekarang mendapat `400` dan koneksinya
ditutup; dulu request-nya dilayani. Request dengan satu cara framing
dilayani seperti sebelumnya.

### 9. MySQL dan MariaDB
<!-- sha256:d69bd49c9e78 -->

`daravel_mysql` tidak lagi bergantung pada `mysql_dart`: client wire
protocol-nya, mysql_dart 4.0.1, disertakan (vendored) di dalam paket,
sehingga dipelihara dan dirilis bersama Daravel. Penyertaan itu tidak
mengubah apa yang dikerjakan client tersebut. Yang bisa terlihat oleh
aplikasi darinya:

- `previous` dari `QueryException` sekarang adalah `MySQLException`,
  `MySQLServerException`, `MySQLClientException`, atau
  `MySQLProtocolException` dari `package:daravel_mysql`. Pemeriksaan
  seperti `e.previous is MySQLServerException` dengan class yang di-import
  dari `package:mysql_dart/exception.dart` tidak lagi cocok: import
  class itu dari `package:daravel_mysql/daravel_mysql.dart`. File yang
  meng-import kedua library dan menyebut salah satu dari empat class itu
  mendapat error ambiguous import sampai salah satunya disembunyikan.
- Aplikasi yang meng-import `mysql_dart` secara langsung harus
  mencantumkannya di `pubspec.yaml` sendiri: paket itu tidak lagi ikut
  bersama `daravel_mysql`.
- Callback `MySqlDriver(onConnectionOpen:)` yang parameternya bertipe
  `MySQLConnection` dari mysql_dart tidak lagi bisa dikompilasi: hapus
  tipenya.

Dua perubahan lain di database ini:

- `DB_STATEMENT_CACHE_SIZE` yang di-set dan bukan bilangan bulat minimal 1
  sekarang menghentikan boot (koneksi default) atau menggagalkan
  koneksinya; dulu diabaikan
  ([Prepared statement](database.md#prepared-statement-di-mysql-dan-mariadb)).
- Dengan statement timeout di mode `server`, yang merupakan default, dan
  `DB_QUERY_TIMEOUT` 1,5 detik atau lebih (default-nya 30 detik), menunggu
  row lock sekarang gagal setengah detik atau lebih sebelum timeout, dengan
  error 1205, yang dicoba lagi oleh `transaction(attempts:)`
  ([Statement timeout](database.md#statement-timeout-di-mysql-dan-mariadb)).

### 10. Tanggal yang dibaca dari teks
<!-- sha256:73e75f414011 -->

Ada dua perubahan. Yang pertama untuk server yang zona waktunya (`TZ`, atau
zona sistem bila `TZ` tidak di-set) bukan UTC; yang kedua berlaku di setiap
zona.

Teks tanpa zona yang dibaca `parseDateTime` dan cast tanggal tidak lagi
bergantung pada zona mesin: di zona yang punya daylight saving time, waktu
jam dinding pada jam yang dilompati sekarang terbaca seperti tertulis,
dalam UTC, sedangkan dulu terbaca satu jam lebih lambat, dan
`DatabaseNotification.createdAt` serta `readAt` membaca teks ISO-8601 tanpa
zona sebagai UTC, bukan dalam zona mesin. Untuk kolom yang menyimpan jam
dinding zona lain, 1.29 punya `Cast.dateTimeIn` dan `Cast.dateIn`, lihat
[Berbagi database dengan aplikasi Laravel yang tidak di UTC](database.md#berbagi-database-dengan-aplikasi-laravel-yang-tidak-di-utc).

`toJson` tidak lagi memanggil `getAttr` yang di-override untuk kolom
`Cast.dateTime` atau `Cast.date` yang nilainya diberikan driver sebagai
teks tanggal SQL (selalu di MySQL dan MariaDB, di SQLite bila disimpan
begitu), seperti `attributesToArray` di Laravel tidak memanggil
`getAttribute`. Model yang mengubah tanggal seperti itu di `getAttr`
mendeklarasikan accessor untuk kolom tersebut.

### 11. SQLite: migration yang membangun ulang tabel yang dirujuk
<!-- sha256:6b30b27c983c -->

Di SQLite, pembangunan ulang tabel di dalam transaksi (setiap migration
berjalan di dalam transaksi secara default) sekarang gagal dengan
`StateError` dan tidak mengubah apa pun bila tabel lain merujuk tabel yang
dibangun ulang itu dengan `ON DELETE CASCADE`, `SET NULL`, atau
`SET DEFAULT` dan punya baris yang berisi key; dulu baris-baris itu
terhapus atau dikosongkan. Override `bool get withinTransaction => false`
di migration seperti itu. Test `refreshDatabase` (`db.test`) juga berjalan
di dalam transaksi: test yang membangun ulang tabel induk seperti itu
selagi tabel anaknya punya baris sekarang mendapat `StateError`; hapus
baris anaknya lebih dulu, atau tulis test itu dengan `test` dan
`migrateFresh()`.

### 12. `whereLike` dan huruf di luar ASCII
<!-- sha256:5b914bbb8db5 -->

- Di SQLite, `whereLike(column, pattern)` default, yang case-insensitive,
  sekarang menulis `column LIKE ?`, seperti `SQLiteGrammar` di Laravel.
  Huruf besar-kecil tetap diabaikan untuk `A` sampai `Z`, tetapi
  `whereLike('name', 'Élan')` sekarang menemukan `Élan` dan tidak lagi
  `élan`.
- Di PostgreSQL sekarang ditulis `LOWER(column) LIKE LOWER(?)`, sehingga
  barisnya mengikuti cara database mengubah huruf menjadi huruf kecil; di
  database dengan locale libc yang `LC_CTYPE`-nya `C` atau `POSIX`, huruf
  kapital di luar ASCII tidak lagi cocok dengan huruf kecilnya.
- `whereLike(column, pattern, caseSensitive: true)` sekarang membedakan
  huruf besar-kecil di SQLite, MySQL, dan MariaDB; dulu tidak: query yang
  mengandalkan `alice` cocok untuk `Alice` mengembalikan lebih sedikit
  baris.

### 13. Upload: CSV menjadi `text/csv`
<!-- sha256:5396e093ffe5 -->

Upload teks yang merupakan CSV menurut uji libmagic (kebanyakan file
berpemisah koma dengan tiga kolom dan baris atau lebih) sekarang `text/csv`
dan `csv` untuk `UploadedFile.mimeType`; dulu `text/plain` dan `txt`:
`mimes:txt` tanpa `csv`, dan `mimetypes:text/plain` tanpa `text/csv`,
sekarang menolaknya, dan `hashName()`, `store()`, serta `extension` memberi
`.csv` untuk file itu. `mimes:csv,txt` menerimanya dalam kedua keadaan.
Teks 8-bit (Windows-1252, ISO-8859-1) dan teks UTF-16 dengan byte order
mark sekarang terbaca sebagai `text/plain`; dulu
`application/octet-stream` ([Upload file](validation.md#upload-file)).

### 14. `daravel_medialibrary`: konversi bergiliran
<!-- sha256:00a750b5af34 -->

- Bila 64 giliran sudah menunggu di satu isolate, upload yang konversinya
  harus dibuat saat file ditambahkan membuat `toMediaCollection` melempar
  `ConversionQueueFullException` sebelum apa pun darinya disimpan; request
  menjawabnya `503`, dan client bisa mengirim upload itu lagi. Di 1.28
  semuanya menunggu. `MEDIA_CONVERSION_MAX_QUEUE=none` mengembalikan
  perilaku itu.
- `MEDIA_MAX_CONCURRENT_CONVERSIONS` sekarang menghitung media yang
  konversinya berjalan bersamaan, masing-masing men-decode gambarnya satu
  kali untuk semua konversinya; dulu yang dihitung adalah konversi.
- Saat sebuah file ditambahkan, `registerMediaConversions` juga dipanggil
  dengan media yang belum disimpan, `id`-nya null, untuk memeriksa antrean
  konversi sebelum apa pun disimpan: kode di sana yang membaca `id` harus
  memperhitungkan hal itu.
- File media yang merupakan CSV menurut uji di butir 13 disimpan dengan
  `mime_type` `text/csv`: `acceptsMimeTypes(['text/plain'])` sekarang
  menolaknya, jadi cantumkan `text/csv` juga.
- `Disk` buatan sendiri sekarang menerima `putStream` untuk `addMedia`,
  `addMediaFromPath`, dan `addMediaFromDisk` dari disk lain, dan `copy`
  untuk `addMediaFromDisk` di disk media itu sendiri; dulu menerima `put`
  dengan seluruh isi file. Disk sumber `addMediaFromDisk` menerima `size`
  dan `readStream`; dulu menerima `getBytes`.
- Dengan `daravel_s3`, file media sekarang punya `Content-Type` yang dibaca
  dari isinya; dulu dari ekstensinya. Objek yang disimpan sebelumnya tetap
  dengan tipenya.

Lihat [Konversi](medialibrary.md#konversi).

### 15. Test memilih database lewat `DB_CONNECTION`
<!-- sha256:d3ab64a105aa -->

Test yang `env`-nya (pada `bootTestApp` atau `testEnv`) men-set
`DB_CONNECTION` ke `mysql`, `mariadb`, atau `pgsql` bersama `DB_DATABASE`
sekarang tersambung ke server itu; dulu test berjalan di SQLite in-memory:
arahkan ke database test, atau tambahkan `'DB_URL': 'sqlite::memory:'` agar
tetap di SQLite seperti di 1.28. Tanpa `DB_DATABASE`, database-nya tetap
`:memory:`, dan membuka koneksi itu melempar `ConfigException` sebelum ada
koneksi yang dibuat; begitu juga test yang memakai koneksi bawaan bernama
`pgsql`, `mysql`, atau `mariadb` lewat namanya, yang dulu berjalan di
SQLite in-memory. Test yang hanya men-set `DB_DATABASE` sekarang memakai
file SQLite itu. `testEnv()` sekarang berisi
`DB_DATABASE=:memory:` dan `DB_URL` kosong, bukan lagi
`DB_URL=sqlite::memory:`, jadi test yang membandingkan `testEnv()` dengan
sebuah map melihat nilai baru. Di luar test pun, koneksi PostgreSQL, MySQL,
atau MariaDB yang dikonfigurasi dengan database `:memory:` sekarang
melempar `ConfigException` saat dibuka.

### 16. Nama publik baru bisa bentrok dengan nama Anda
<!-- sha256:dc0568d0ac8e -->

1.29 menambah nama publik ke `package:daravel` dan paket lainnya. Di antara
nama top-level-nya ada `MaintenanceModeDriver`, `FileBasedMaintenanceMode`,
`CacheBasedMaintenanceMode`, `DiskWriteOptions`, `WriteOptionsDisk`,
`TemporaryUrlDisk`, `TemporaryUploadDisk`, `PresignedRequest`,
`PresignedPost`, `TraceContext`, `ColumnGeneration`,
`ColumnGenerationType`, `DatabaseBatchRepository`, dan
`AttemptReclaimableQueueDriver`, serta di `package:daravel_medialibrary`
`InvalidUrl`, `MimeTypeNotAllowed`, `UnreachableUrl`,
`ConversionQueueFullException`, `PresignedMediaUpload`, dan
`InvalidUploadToken`. File yang meng-import class Anda dengan salah satu
nama itu, dan meng-import paketnya tanpa prefix, tidak lagi bisa
dikompilasi di tempat nama itu dipakai (`ambiguous_import`): sembunyikan
nama dari paket di file itu atau ganti nama class Anda. Selain itu:

- `QueryBuilder` dan `ModelQuery` punya banyak method `or…` baru,
  `whereNested`, `whereNotLike`, dan `orWhereNotLike`, `QueryBuilder` juga
  `paginateJson`, dan `ModelQuery` juga `whereNot`, `whereNotBetween`,
  `whereExists`, `whereNotExists`,
  `whereJsonContains`, `whereJsonLength`, `whereAll`, `whereNone`, dan
  `havingRaw`: extension aplikasi pada salah satu tipe itu yang
  mendeklarasikan member dengan salah satu nama tersebut sekarang tertutup
  oleh method dari class-nya.
- Model dengan `InteractsWithMedia` yang mendeklarasikan instance member
  bernama `addMediaFromUrl`, `addMediaFromStream`, `addMediaFromBase64`,
  atau `addMediaFromPresignedUpload` dengan signature lain tidak lagi bisa
  dikompilasi.
- `Cast` adalah sealed class dengan dua subtipe baru, `ZonedDateTimeCast`
  dan `ZonedDateCast`: `switch` yang menyebut setiap subtipe `Cast` tanpa
  default case tidak lagi bisa dikompilasi sampai menangani keduanya.
- Class yang `implements Migration` sekarang juga harus
  mengimplementasikan `withinTransaction`
  (`bool get withinTransaction => true` mempertahankan transaksinya).

Changelog mencantumkan setiap nama baru di bawah "Upgrading can change what
an application sees" ([Versioning](releases.md#versioning)).

### Yang juga perlu diketahui untuk 1.29
<!-- sha256:2aecb1679500 -->

- `dartisan down` dan `up` sekarang mem-boot aplikasi, jadi aplikasi yang
  tidak bisa boot tidak lagi bisa diturunkan atau dinaikkan dengan
  keduanya: hapus `storage/framework/down` secara manual dalam keadaan itu.
  `APP_MAINTENANCE_DRIVER` selain `file`, `cache`, atau kosong, yang dulu
  diabaikan, sekarang menghentikan boot, dan payload `down` yang entri
  `except`-nya tanpa garis miring di depan, dengan garis miring di
  belakang, atau memuat `*` sekarang membiarkan lebih banyak path terbuka
  daripada sebelumnya
  ([Mode maintenance](deployment.md#mode-maintenance)).
- `daravel_permission`: `PERMISSION_GUARD` yang kosong
  (`PERMISSION_GUARD=`) dulu membuat nama guard kosong; sekarang nilainya
  `web`, sama seperti bila tidak di-set. Role dan permission yang dibuat
  dengan guard kosong itu tidak lagi terjangkau: pindahkan dengan
  `UPDATE roles SET guard_name = 'web' WHERE guard_name = ''` dan hal yang
  sama pada `permissions`, lalu `dartisan permission:cache-reset`.
- Server produksi yang menyimpan cache, rate limit, atau lock unique job di
  store `memory`, `array`, `process`, atau `file`, termasuk nilai
  default-nya, menulis satu peringatan saat start, kecuali
  `APP_CLUSTERED=false` di-set. Server tetap start.
- Membaca key konfigurasi yang tidak didefinisikan section mana pun menulis
  peringatan satu kali per key di tiap isolate.
- Job yang terpotong saat Horizon berhenti sekarang langsung kembali, tidak
  lagi setelah `QUEUE_RETRY_AFTER`. Bila tidak ada percobaan tersisa
  (`tries` bernilai 1 secara default), worker berikutnya mencatatnya di
  `failed_jobs` dengan `MaxAttemptsExceededException` tanpa menjalankannya.
- String command terjadwal yang memuat opsi
  (`schedule.command('queue:prune-batches --hours=48')`) sekarang
  menjalankan command itu dengan opsinya; dulu seluruh string dianggap nama
  command dan task itu gagal setiap kali dijalankan.
- Rule tanggal membaca tanggal relatif: `after:today`, `before:tomorrow`,
  dan `after:+1 week` sekarang dibandingkan dengan tanggal saat ini; dulu
  setiap nilai gagal, jadi rule yang mengandalkan kegagalan itu sekarang
  meloloskan nilai. Field bernama `today`, `tomorrow`, atau yang mirip
  tanggal relatif lain tidak lagi dibaca oleh rule tanggal yang
  menyebutnya.
- Request dengan header `traceparent` yang valid punya `trace_id`,
  `span_id`, dan `parent_span_id` di log context-nya, di samping
  `request_id`: pipeline log melihat tiga key tambahan pada baris-baris
  itu.
- Response `daravel_teobiefy` membawa frame zstd terkompresi; dulu frame
  tersimpan (stored). Setiap decoder zstd membaca keduanya, jadi client
  tidak perlu diubah; `TEOBIEFY_ZSTD=stored` mengembalikan frame 1.28.
- Query yang group bersarangnya kosong dulu gagal dengan syntax error SQL
  dan sekarang berjalan tanpa kondisi itu: pencarian database
  `daravel_scout` pada model yang `toSearchableArray()`-nya tidak menyebut
  kolom, dan `Filter.multiLike([])` dari `daravel_teorion`, sekarang
  mengembalikan setiap baris yang diizinkan bagian query lainnya.
- Dengan `COMPAT_LARAVEL_VERSION` 8 sampai 11, body `simplePaginate()`
  tidak lagi memuat `current_page_url`, dan dengan nilai 8 body
  `cursorPaginate()` tidak lagi memuat `next_cursor` dan `prev_cursor`.
  Nilai default, 12, menulis key yang sama seperti sebelumnya.
- `daravel_excel`: file compound OLE2 (workbook `.xls`, workbook yang
  dilindungi password) yang diberikan ke `Excel.import` atau
  `Excel.toArray` sekarang melempar
  `UnsupportedSpreadsheetFormatException`; dulu melempar error lain atau,
  bila bernama `.csv`, terbaca sebagai baris-baris acak.
- Request htmx untuk halaman dashboard (Pulse, Horizon, Reverb, log viewer)
  mendapat `204` dengan `HX-Redirect`, bukan halamannya.
- `dartisan test:stress` mengukur redirect, tidak mengikutinya, dan
  `dartisan new` yang dijalankan dari source checkout tanpa `--path-deps`,
  `--path`, atau `--source` keluar dengan kode 1, tidak membuat proyek.
- Server yang diminta berhenti sekarang menunggu request yang sedang
  berjalan, paling lama `SHUTDOWN_TIMEOUT` (30 detik secara default); dulu
  server berakhir 250 ms setelah sinyal, apa pun yang sedang ditangani.
  Jaga agar grace period dari yang menghentikan server lebih panjang dari
  timeout itu, atau turunkan timeout-nya: `docker stop` dan Docker Compose
  menunggu 10 detik, Kubernetes 30 detik. Embedded worker
  (`serve --embed-queue`, `--embed-scheduler`, `--embed-worker`) berhenti
  dalam waktu yang sama, selagi request diselesaikan
  ([Graceful shutdown](operations.md#graceful-shutdown)).
- Dengan lebih dari satu isolate, `HTTP_MAX_HEADER_BYTES`,
  `HTTP_MAX_HEADER_LINE_BYTES`, dan `HTTP_MAX_HEADERS` sekarang diterapkan;
  dulu worker memakai batas default, apa pun isi ketiganya. Server yang
  memasang batas lebih ketat mulai menjawab `431` untuk request yang
  melewatinya.
- `HTTP_MAX_CONCURRENCY` (`serve --max-concurrency`) adalah pengaturan baru,
  dan bernilai `auto` bila tidak diatur: selama handler sebuah worker
  mengantre untuk koneksi pool PostgreSQL atau MySQL yang sibuk, worker
  menjalankan kira-kira sebanyak yang bisa dilayani pool itu dan request
  lain menunggu giliran sesuai urutan datangnya. Pada bacaan Chirper dengan
  400 koneksi, satu worker menjawab 2 008 sampai 2 015 request per detik,
  dan 1 305 tanpanya. Kerugiannya: request yang tidak menjalankan query ikut
  menunggu di antrean itu (206 ms di tengah beban tersebut, 2,5 ms
  tanpanya), dan ekspor dengan ratusan query mendapat bagian pool yang lebih
  besar daripada bacaan di sampingnya. Metrik: lama menunggu giliran tidak
  masuk ke `http_request_duration_seconds` dan request yang mengantre tidak
  terhitung di `http_requests_in_flight`, jadi tambahkan
  `http_requests_waiting` ke dashboard, alert, dan autoscaling yang
  memakainya; `HTTP_REQUEST_TIMEOUT` mulai dihitung sesudah menunggu.
  Handler di server yang menunggu layanan lain, tidak memakai database, atau
  memakai SQLite berjalan seperti sebelumnya. Atur ke `0` atau `off` untuk mematikannya, atau ke sebuah
  angka untuk menetapkan batasnya; `HTTP_MAX_QUEUE_DELAY` lalu ikut
  menghitung lama menunggu giliran
  ([Konkurensi handler](deployment.md#konkurensi-handler)).

## Upgrade ke 1.28
<!-- sha256:c97d1d194e56 -->

Bagian ini untuk aplikasi yang berjalan di Daravel 1.27.x, baik yang
berhenti di 1.28 maupun yang lanjut ke rilis setelahnya. Isinya perubahan
di 1.28 yang paling mungkin menghentikan aplikasi seperti itu atau mengubah
perilakunya,
dari yang paling berat, beserta apa yang perlu dilakukan untuk
masing-masing. Baca butir 1 dan 2 bagian ini sebelum menjalankan
`dartisan upgrade`, karena keduanya perlu ditangani lebih dulu.

### 1. Dart 3.14 atau lebih baru
<!-- sha256:260d60bcf44b -->

Setiap paket 1.28 mensyaratkan Dart SDK `^3.14.0`, yang dibawa Flutter 3.50
atau lebih baru; 1.27 mensyaratkan `^3.13.0`. Pada SDK yang lebih lama,
`dart pub get` untuk `pubspec.yaml` yang meminta 1.28 gagal: version solving
berhenti dengan pesan yang menyebut versi SDK yang disyaratkan paket.
Upgrade SDK lebih dulu, beserta semua tempat yang mengunci versinya:
`.fvmrc`, tag image `dart:<versi>` di `Dockerfile`, dan `sdk:` pada job CI.
`environment: sdk` di `pubspec.yaml` aplikasi sendiri boleh tetap seperti
semula.

### 2. MySQL dan MariaDB: koneksi memakai UTC
<!-- sha256:362e4d79bc05 -->

Yang terdampak: aplikasi di MySQL atau MariaDB yang server database-nya
berada di zona waktu selain UTC, dan yang tidak men-set `DB_TIMEZONE` (zona
waktu yang diminta setiap koneksi ke server). Di 1.27 koneksi mengikuti zona
server; di 1.28 zonanya `+00:00`. Tidak ada yang gagal: nilai `TIMESTAMP`
yang ditulis sebelum upgrade (`created_at` dan `updated_at` adalah kolom
seperti itu pada tabel yang dibuat dengan `timestamps()`) terbaca bergeser
sebesar offset server, dan nilai baru menyimpan waktu sebenarnya. Sebelum
aplikasi dijalankan di 1.28, set `DB_TIMEZONE` ke jawaban
`SELECT @@session.time_zone` pada koneksi yang tidak men-set zona waktu
(sering kali `SYSTEM`), sehingga semuanya tetap seperti semula, atau
perbaiki baris yang sudah tersimpan seperti dijelaskan di
[Zona waktu session](database.md#zona-waktu-session). Bila `DB_TIMEZONE`
sudah di-set, atau server berada di UTC, tidak ada yang berubah.

### 3. Pengaturan TLS database diperiksa
<!-- sha256:a7495a232b74 -->

`DB_SSLMODE` mengatur TLS antara aplikasi dan server database, dan
`DB_SSLROOTCERT` menunjuk file CA yang menandatangani sertifikat server.

Di PostgreSQL:

- `DB_SSLMODE` selain `disable`, `allow`, `prefer`, `require`, `verify-ca`,
  atau `verify-full` (misalnya `required`) menghentikan boot dengan
  `ConfigException`, `DB_SSLMODE "required" is not a PostgreSQL SSL mode`.
  Versi 1.27 tersambung tanpa TLS. Itu berlaku untuk koneksi default;
  koneksi lain gagal dengan cara yang sama saat pertama dipakai.
- `require` bersama `DB_SSLROOTCERT` juga menghentikan boot: pakai
  `verify-full`, atau `require` tanpa `DB_SSLROOTCERT`.
- `verify-ca`, yang di 1.27 tidak dienkripsi, sekarang dienkripsi serta
  memeriksa sertifikat dan nama host, seperti `verify-full`.
- Mode dibaca tanpa membedakan huruf besar-kecil dan dengan `_` sebagai
  `-`: `REQUIRE` dan `verify_full`, yang di 1.27 tersambung tanpa TLS,
  sekarang dienkripsi, dan `verify_full` memeriksa sertifikat.

Di MySQL dan MariaDB:

- `verify-full`, `verify-ca`, dan `VERIFY_IDENTITY` tidak memeriksa apa pun
  di 1.27: seperti setiap mode selain `disable`, koneksinya dienkripsi dan
  sertifikatnya tidak dilihat. Sekarang ketiganya memeriksa bahwa sertifikat
  berantai ke root yang dipercaya sistem atau ke CA di `DB_SSLROOTCERT`
  atau `MYSQL_ATTR_SSL_CA`, dan bahwa sertifikat itu menyebut `DB_HOST`.
  Koneksi gagal dengan `HandshakeException` bila server memakai sertifikat
  yang dibuat MySQL atau MariaDB saat pertama kali dijalankan, sertifikat
  dari CA yang tidak disebut sistem maupun pengaturan tadi, atau sertifikat
  yang tidak menyebut `DB_HOST`. Berikan CA-nya, sambungkan dengan nama yang
  ada di sertifikat, atau pakai `require` tanpa CA, yang mengenkripsi tanpa
  memeriksa seperti di 1.27.
- CA di `DB_SSLROOTCERT` atau `MYSQL_ATTR_SSL_CA`, yang tidak dibaca 1.27,
  sekarang menyalakan pemeriksaan itu juga bila dipakai bersama `require`,
  `REQUIRED`, dan `PREFERRED`. Bila `DB_SSLMODE` tidak di-set, CA itu
  menyalakan TLS, yang di 1.27 mati, sekaligus pemeriksaannya.
- `DB_SSLMODE` yang di-set tetapi kosong, `DISABLED`, dan `disable` yang
  ditulis dengan huruf besar-kecil lain (`DISABLE`) berarti TLS tanpa
  pemeriksaan di 1.27, yang mengenkripsi untuk setiap nilai selain
  `disable`. Sekarang nilai-nilai itu berarti tanpa TLS, kecuali nilai
  kosong bersama CA, yang menyalakan TLS dengan pemeriksaan seperti nilai
  yang tidak di-set. Bila TLS sekarang mati, server atau akun yang
  mewajibkan TLS menolak koneksinya, dan yang lain menerimanya tanpa
  enkripsi: set `require` agar tetap dienkripsi.

Tabel di [TLS ke server database](database.md#tls-ke-server-database)
memuat setiap mode.

### 4. Satu statement per `DB.statement`
<!-- sha256:22c44accf77c -->

Di SQLite, MySQL, dan MariaDB, `DB.statement` dan `DB.insertGetId` tanpa
binding dulu menjalankan setiap statement di dalam SQL-nya, begitu juga
`DB.select` tanpa binding di MySQL dan MariaDB; sekarang statement kedua
ditolak dan tidak ada yang dijalankan. Pemanggilan itu
melempar `QueryException`: di SQLite, `previous`-nya adalah
`MultipleStatementsException`
(`SQLite refused SQL holding several statements; run a script with DB.unprepared.`),
di MySQL dan MariaDB isinya syntax error dari server (1064). Yang paling
sering terkena adalah migrasi atau seeder yang menjalankan skrip dalam satu
panggilan: jalankan skrip itu dengan `DB.unprepared(sql)`, yang tidak
mem-bind apa pun, jadi jangan masukkan input ke SQL-nya. `;` di akhir bukan
statement kedua. Lihat
[Satu statement per panggilan, dan skrip](database.md#satu-statement-per-panggilan-dan-skrip).

### 5. Dashboard tertutup di luar `APP_ENV=local`
<!-- sha256:73ac40fa06a2 -->

Pulse (`daravel_pulse`) dan log viewer (`daravel_log_viewer`) menjawab `403`
di setiap environment selain `local`, termasuk `testing`, sampai sebuah gate
(`viewPulse`, `viewLogViewer`) atau callback (`Pulse.auth`,
`LogViewer.auth`) mengizinkan request-nya.

Middleware saja tidak lagi membukanya: `withPulse(middleware: ['auth'])`
sekarang menjawab `403` kepada pengguna yang sudah masuk (request tanpa
pengguna tetap mendapat `401` dari `auth`), begitu juga
`withLogViewer(middleware: ['auth', 'can:view-logs'])` dari panduan log
viewer sebelumnya, yang nama gate-nya berbeda. Pulse di belakang
`['auth', 'can:viewPulse']` dengan gate itu sudah didefinisikan tetap
berjalan seperti sebelumnya.

Definisikan gate yang diminta paketnya, misalnya
`gate.define('viewLogViewer', (user, args) => user is User && user.isAdmin)`,
atau pasang callback di dalam `createApp` untuk aplikasi tanpa session. Gate itu
ditanya tentang user dari guard default, `AUTH_GUARD`, yang bernilai `token` bila
tidak diisi. Aplikasi yang hanya mendaftarkan `web` mengisi `AUTH_GUARD=web`; tanpa
itu administrator yang sudah login pun mendapat `403`. Test
yang membuka dashboard memasang callback (`Pulse.auth((request) => true)`)
dan menghapusnya di `tearDown` (`Pulse.auth(null)`). Lihat "Siapa yang boleh
melihat" untuk [Pulse](pulse.md#siapa-yang-boleh-melihat) dan
[log viewer](log-viewer.md#siapa-yang-boleh-melihat).

### 6. JWT tanpa `exp` ditolak
<!-- sha256:4785586d07f2 -->

Guard JWT sekarang mewajibkan klaim `exp` (waktu kedaluwarsa): token
bertanda tangan tanpa klaim itu, yang diterima 1.27 dan tidak pernah
kedaluwarsa, dijawab `401` seperti token tidak sah lainnya. Token yang
diterbitkan guard (`Auth.issueJwt`) sejak dulu memuat `exp`, jadi ini
menyangkut token yang ditandatangani di tempat lain: oleh layanan lain, atau
oleh kode Anda sendiri tanpa `exp`. Minta penerbitnya menambahkan `exp`,
atau kosongkan `JWT_REQUIRED_CLAIMS` agar token seperti itu diterima lagi;
saat boot muncul peringatan tentang hal itu di produksi.
`JWT_REQUIRED_CLAIMS` memuat klaim yang wajib ada di setiap token, dipisah
koma, dan bernilai `exp` bila tidak di-set. `exp`, `nbf`, atau
`iat` yang bukan angka selalu ditolak, apa pun pengaturannya. Lihat
[JWT](auth.md#jwt).

### 7. Body JSON dan form di atas 1 MiB
<!-- sha256:b5668eeb705e -->

Yang terdampak: aplikasi tanpa `BodyLimitsMiddleware` di middleware
global-nya; proyek yang dibuat `dartisan new` memilikinya dan sudah memakai
batas ini. Tanpa middleware itu, body JSON atau
`application/x-www-form-urlencoded` di atas 1 MiB, yang di 1.27 dibaca
sampai `HTTP_MAX_BODY` (50 MiB), ditolak dengan `413`
(`The POST data is too large.`). Naikkan batasnya dengan
`HTTP_MAX_JSON_BODY` atau `HTTP_MAX_FORM_BODY` (dalam byte; `0` membaca
sampai `HTTP_MAX_BODY` seperti sebelumnya), atau untuk satu route dengan
`.bodyLimit(bytes)`; [Konfigurasi](configuration.md#variabel-umum) memuat
daftar variabelnya. Body JSON yang bersarang 512 tingkat atau lebih dibaca
sebagai input kosong, sehingga rule `required` menjawab `422`;
`HTTP_JSON_MAX_DEPTH` mengatur kedalaman itu.

### 8. Nama publik baru bisa bentrok dengan nama Anda
<!-- sha256:96029bc5853d -->

1.28 menambah banyak nama publik ke `package:daravel` dan paket lainnya,
di antaranya `Field`, `Patch`, `Channels`, `Ability`, dan `Mw`. File yang
meng-import class Anda dengan salah satu nama itu, dan meng-import paketnya
tanpa prefix, tidak lagi bisa dikompilasi di tempat nama itu dipakai:
`ambiguous_import`,
`The name 'Patch' is defined in the libraries ...`. Sembunyikan nama milik
paket di file itu (`import 'package:daravel/daravel.dart' hide Patch;`) atau
ganti nama class Anda. Class yang dideklarasikan di file yang memakainya
tidak bentrok. Changelog mencantumkan setiap nama baru di bawah "Upgrading
can change what an application sees" ([Versioning](releases.md#versioning)).

### 9. Gambar besar tidak mendapat konversi
<!-- sha256:ac075c2d727d -->

Yang terdampak: aplikasi yang mengonversi gambar dengan
`daravel_medialibrary`. Gambar tidak lagi dikonversi bila header-nya
menyatakan lebih dari 40 juta piksel (`MEDIA_MAX_IMAGE_PIXELS`, dihitung
sebagai RGBA 8-bit, sehingga PNG RGBA 16-bit dihitung dua kali) atau lebih
dari 1 000 frame (`MEDIA_MAX_IMAGE_FRAMES`), bila metadatanya melewati
batas yang dicantumkan di [Batas](medialibrary.md#batas), atau bila
gambarnya bukan JPEG, PNG, GIF, WebP, BMP, atau TIFF. Foto ukuran penuh
kamera 45 MP, atau mode 48 MP sebuah ponsel, berada di atas bawaannya.
File aslinya tetap tersimpan; konversi `nonQueued()` membuat
`toMediaCollection` melempar exception (`ImageTooLargeException` untuk
ukuran atau metadata yang melewati batas, `ImageConversionException` untuk
yang lain), dan konversi yang di-queue menggagalkan job-nya. Ukuran di
bawah 1 pada `width()`, `height()`, `fit()`, atau `crop()` juga
menggagalkan konversi. Naikkan `MEDIA_MAX_IMAGE_PIXELS` atau
`MEDIA_MAX_IMAGE_FRAMES` bila gambar seperti itu memang diharapkan; memori
ikut bertambah. Satu isolate menjalankan paling banyak dua konversi
sekaligus (`MEDIA_MAX_CONCURRENT_CONVERSIONS`), di worker `Concurrency`
milik framework, yang dipakai bersama dengan task aplikasi.
`daravel_medialibrary` membutuhkan `image` 4.13.1 atau lebih baru.

### Yang juga perlu diketahui untuk 1.28
<!-- sha256:48b491f54e3e -->

- Boot juga berhenti (`ConfigException`) bila `METRICS_TOKEN` di-set tetapi
  kosong, bila `BCRYPT_ROUNDS` di luar 4 sampai 31, dan bila sebuah guard
  didaftarkan dengan nama selain namanya sendiri atau dengan nama guard
  yang sudah terdaftar.
- Header request punya batas: `431` untuk satu header di atas 16 KiB, lebih
  dari 32 KiB seluruhnya, atau lebih dari 100 header
  (`HTTP_MAX_HEADER_LINE_BYTES`, `HTTP_MAX_HEADER_BYTES`,
  `HTTP_MAX_HEADERS`; `0` untuk tanpa batas), lihat
  [Konfigurasi](configuration.md#variabel-umum).
- [Validasi](validation.md) memutuskan lebih banyak kasus seperti Laravel:
  `required_if:qty,5` berlaku untuk `'05'` dan `5.0`, `confirmed` gagal
  untuk `1234` terhadap `'1234'`, `distinct` menganggap `1` dan `1.0`
  duplikat, `boolean:strict` hanya menerima `true` dan `false`, dan `email`
  menerima `user@localhost`.
- String `unique:` dan `exists:` menerapkan syarat where `column,value` yang
  menyusul argumennya, seperti Laravel (`exists:users,id,active,1`); 1.27
  mengabaikannya, jadi rule seperti itu sekarang bisa gagal di tempat yang
  dulu lulus. Kolom tanpa nilainya (`exists:users,id,active`) menjadi
  `ArgumentError` saat request atau test memvalidasi dengannya; `dartisan
  lint` melaporkan string seperti itu.
- `email:dns`, `email:filter`, dan mode `email` lainnya diterima lalu
  diabaikan di 1.27. Sekarang mode itu berlaku, dengan `email:dns`
  memeriksa domainnya, kecuali `email:spoof`, yang melempar
  `UnsupportedError` saat rule dibangun: request yang memvalidasi dengannya
  sekarang gagal.
- `queue:clear` membutuhkan `--force` bila `APP_ENV=production`: tanpa flag
  itu perintahnya sekarang tidak menghapus apa pun dan keluar dengan 1.
- `sum()` tanpa baris bernilai `0`, bukan `null`.
- `where(column, '!=', null)` sekarang menjadi `IS NOT NULL`; 1.27
  membandingkan kolom dengan teks `!=`. `where(column, '>', null)`, dan
  `null` dengan perbandingan lain seperti `<` atau `>=`, sekarang melempar
  `ArgumentError`.
- `makeVisible` pada model tanpa daftar `visible:` menambahkan atribut yang
  disebut ke output, bukan hanya menampilkan atribut itu, lihat
  [Serialisasi](orm.md#serialisasi).
- Broadcast yang dibuat di dalam transaksi database menunggu commit dan
  dibuang saat rollback; `BROADCAST_AFTER_COMMIT=false` mengirim seketika,
  seperti sebelumnya, lihat [Broadcasting](broadcasting.md#origin-dan-batas).
- MySQL dan MariaDB: statement yang dihentikan karena melewati
  `DB_QUERY_TIMEOUT` (30 detik) gagal dengan `QueryException` yang
  `previous`-nya `StatementTimeoutException`, dan statement tulis yang menunggu lock baris
  juga berakhir setelah waktu itu (error 1205), bukan setelah 50 detik
  bawaan server, lihat
  [Statement timeout](database.md#statement-timeout-di-mysql-dan-mariadb).
- Counter rate limit disimpan di bawah SHA-1 key-nya
  (`RateLimiter.storeKey`), sehingga setiap batas mulai dari awal sekali
  saat upgrade, dan entri lama di tabel cache atau di Redis kedaluwarsa
  bersama window-nya. Selama rolling deploy yang versi lama dan barunya
  berbagi store `CACHE_LIMITER=database` atau `redis`, setiap versi
  menghitung di bawah key-nya sendiri, sehingga klien bisa mendapat sampai
  dua kali batasnya hingga semua server menjalankan 1.28. Kode yang membaca
  `limiter.store` dengan sebuah key memberikan `RateLimiter.storeKey(key)`.
  Proyek yang dibuat sebelum 1.28.0 mempertahankan limiter `login`-nya
  seperti semula; limiter milik starter dan template `api` sekarang
  mengubah email ke huruf kecil
  (`(await request.string('email')).toLowerCase()`). Lihat
  [Rate limiting](routing.md#rate-limiting).
- `HASH_CONCURRENCY` yang tidak di-set (atau `0`) tidak lagi berarti satu
  isolate hashing per prosesor di setiap isolate HTTP, melainkan jumlah
  yang disisakan untuk setiap isolate HTTP oleh isolate yang dijalankan
  Dart VM pada saat yang sama, paling banyak satu per prosesor dan paling
  sedikit 1: dengan flag
  VM bawaan dan empat worker `Concurrency`, 11 untuk satu isolate HTTP, 2
  untuk masing-masing dari dua, 1 untuk masing-masing dari tiga atau
  lebih. Di tempat angka itu lebih kecil dari sebelumnya, lonjakan login
  dijawab lebih lambat sementara bagian server lainnya tetap menjawab.
  `HASH_CONCURRENCY=<jumlah prosesor>` mempertahankan angka lama, dan
  bersamanya peringatan `serve` dan macet yang disebutnya; lihat
  [Isolate yang berjalan pada saat yang sama](deployment.md#isolate-yang-berjalan-pada-saat-yang-sama).

Selebihnya, termasuk perbaikan keamanan, ada di
[changelog di GitHub](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md).
