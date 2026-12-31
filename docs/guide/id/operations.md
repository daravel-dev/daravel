<!-- source: operations.md -->
<!-- sha256:7c380b6a5001 -->
# Operasional

Menjalankan Daravel di bawah trafik nyata: berapa isolate, berapa koneksi
database, kapan menolak pekerjaan, apa yang dipantau, dan bagaimana
menghentikannya. Mekanismenya ada di [Deployment](deployment.md); halaman ini
membahas angkanya. Ukur di perangkat Anda sendiri sebelum menetapkan salah
satunya ([Benchmark](benchmarks.md) menunjukkan caranya).

## Isolate
<!-- sha256:84dd101dc909 -->

`APP_ISOLATES=N` menjalankan supervisor dan N worker isolate di satu port.
Setiap worker punya event loop sendiri, sehingga satu worker memakai paling
banyak satu core; satu isolate membiarkan core lainnya menganggur. Bila
tidak diisi, `APP_ISOLATES` berarti [`auto`](#app_isolatesauto): satu
isolate per prosesor yang boleh dipakai, ditahan pada 1 bila konfigurasinya
hanya berjalan di satu isolate.

- Mulailah dengan satu isolate per core (atau vCPU) yang boleh dipakai
  server, lalu ukur. `dartisan doctor` mencatat
  `APP_ISOLATES=1: you are using 1 of N cores` bila Anda sendiri
  mengisi 1.
- Di platform container, jumlah core adalah batas CPU container, bukan
  jumlah core host: dua vCPU berarti `APP_ISOLATES=2`. Di Linux, nilai
  bawaan yang bergantung pada prosesor (`HASH_CONCURRENCY`,
  `Concurrency.maxWorkers`, `REVERB_SERVER_ISOLATES`) dan
  `dartisan doctor` mengikuti batas itu: kuota CPU cgroup, v2 atau v1
  (`docker run --cpus`, CPU limit Kubernetes, `CPUQuota=` systemd) dan
  prosesor yang boleh dipakai proses (`--cpuset-cpus`, `taskset`). Pecahan
  prosesor tidak dihitung: 1,5 menjadi 1. `usableProcessors` adalah angka
  itu untuk kode Anda sendiri. Yang tidak terbaca: kuota yang hanya
  dipasang di pod dan tidak terlihat dari container, serta CPU request
  tanpa limit. Di sana, atur sendiri nilai-nilai itu.
- Isolate yang lebih banyak daripada core hanya menambah context switch,
  bukan throughput.
- Endpoint yang banyak melakukan alokasi per request (seribu baris lebar
  yang di-decode lalu di-encode menjadi JSON) kurang bisa scale di antara
  isolate dalam satu proses: dalam pengukuran, empat isolate hampir tidak
  menambah throughput sementara empat proses menambah 2,6×, kemungkinan
  besar karena isolate-isolate itu berbagi satu heap dan garbage
  collection-nya menghentikan semuanya. Pakai pagination untuk endpoint
  seperti itu, stream per halaman (`Response.streamJson`,
  [Response](responses.md#streaming-array-json-besar)), atau jalankan
  beberapa proses server di belakang proxy
  alih-alih menambah isolate: `APP_PROCESSES=N`
  ([Deployment](deployment.md#beberapa-proses)); skenario benchmark 13
  mengukurnya (`bench/README.md`). `dartisan doctor --production`
  menyarankan `APP_PROCESSES` (setengah jumlah core, dengan
  `APP_ISOLATES=2`) bila satu proses menjalankan empat isolate atau lebih,
  dan bila ada lebih dari satu worker mencatat
  `DART_VM_OPTIONS=--new_gen_semi_max_size=128`, new generation yang lebih
  besar yang sedikit mempersingkat request tersebut (81–90 ms menjadi
  70–77 ms).
- Setiap isolate punya memori sendiri, sehingga state yang disimpan aplikasi
  di static (daftar token yang dicabut, counter, nilai cache) ada satu per
  isolate. Simpan state itu di penyimpanan bersama sebelum menaikkan
  `APP_ISOLATES`: `RateLimiter` untuk batas dan counter,
  `Cache.store('process')` untuk nilai berumur pendek di satu mesin,
  penyimpanan cache `database` atau Redis untuk yang harus bertahan saat
  restart atau sampai ke setiap server (penyimpanan `process` menampung
  `CACHE_PROCESS_MAX_ENTRIES` entri, default 10.000, dan mulai kosong), dan `Auth.jwtGuard().invalidate()` untuk
  JWT. `dartisan lint` melaporkan static seperti itu
  (`no_mutable_static_in_app`).
- State per proses (rate limit, penyimpanan cache `process`, lock, metrik)
  melewati coordinator di isolate supervisor, sehingga batas seperti
  `throttle:60,1` berlaku untuk seluruh server, bukan per worker.
- Coordinator menjawab setiap worker dari satu event loop, jadi biaya
  mengirim sebuah nilai berpengaruh. VM membagi (share) sebuah string
  antar isolate dalam satu proses, tetapi menyalin map atau list, yang
  di-serialize oleh pengirimnya. Round trip terukur ke isolate lain dan
  kembali (Dart 3.13 AOT, `bench/bin/isolate_payload.dart`): dokumen
  888 KB sebagai `Map` memakan 9 ms, sebagai `String` JSON 6 µs, sebagai
  `Uint8List` 0,9 ms, dan sebagai `TransferableTypedData` 0,25 ms. Karena
  itu penyimpanan `process` mengirim nilai berbentuk JSON (map dan list
  persis seperti yang dibangun `jsonDecode`, `Map<String, dynamic>` dan
  `List<dynamic>`) sebagai string JSON dan menyimpannya begitu saja di
  coordinator; angka dikirim sebagai angka, sehingga `increment` tetap
  bekerja. Koleksi bertipe (`Map<String, int>`, `List<String>`) berpindah
  sebagai objek, disalin, dan disalin lagi pada setiap pembacaan dari
  isolate lain: JSON akan mengembalikannya sebagai `Map<String, dynamic>`,
  dan `Cache.get<Map<String, int>>` serta `remember` akan melewatkannya.
  `List<dynamic>` yang panjangnya tetap atau tidak bisa diubah tidak bisa
  dibedakan dari yang growable lewat tipenya, dan kembali sebagai
  growable. Pohon yang mencapai satu koleksi dua kali juga berpindah
  sebagai objek (JSON akan membuat dua salinan; jadi kedua tempat tetap
  satu objek), begitu pula pohon dengan lebih dari 1 048 576 nilai
  (`ProcessStore.jsonShapedValues`). Membedakan semuanya cukup satu
  penelusuran yang mengunjungi setiap nilai sekali, mencocokkan tipe
  runtime setiap map dan list dengan allowlist dan berhenti di yang
  pertama tidak cocok: untuk dokumen 1 MB sekitar 7 ms dibanding 13 ms
  untuk meng-encode-nya (Dart 3.14 AOT), yang dibayar nilai berbentuk JSON
  pada setiap penulisan. Untuk nilai besar yang sering dibaca, bangun sebagai
  `Map<String, dynamic>` (atau `toJson()` dulu) agar tetap memakai string
  bersama. Kode aplikasi yang mengirim pesan
  sendiri antar isolate (coordinator service kustom, tugas compute)
  sebaiknya mengikuti pola yang sama: string untuk apa pun yang bisa
  diwakili JSON, `TransferableTypedData` untuk data biner besar, dan map
  hanya untuk argumen kecil.

### `APP_ISOLATES=auto`
<!-- sha256:a8a6a7d5b0b8 -->

`APP_ISOLATES=auto`, juga `APP_ISOLATES` yang tidak diisi (atau kosong),
membiarkan server memilih jumlahnya saat start: satu isolate HTTP untuk
setiap prosesor yang boleh dipakai, dibagi di antara proses
`APP_PROCESSES`, dan ditahan pada

- 1 dengan SQLite (satu isolate yang menulis),
- 1 dengan state yang akan terpecah di antara beberapa isolate:
  `QUEUE_CONNECTION=memory` (job), `QUEUE_UNIQUE_LOCK_STORE` yang nilai
  atau lock-nya disimpan di setiap isolate (lock job unik dan scheduler,
  sinyal queue), `CACHE_STORE` atau `CACHE_LIMITER` yang penyimpanannya
  menyimpan state di setiap isolate (`memory`, `array`, atau penyimpanan
  `withCacheStore` yang scope-nya isolate), `PENNANT_STORE=array` (fitur;
  default saat `APP_ENV=testing`), dan apa yang disebut package lewat
  `withIsolateState`: `SESSION_DRIVER=array` dan driver `cache` di
  penyimpanan seperti itu (daravel_session: login di satu isolate tidak
  dikenal isolate lain), `MCP_SESSION_STORE=memory` dan endpoint
  `router.mcp` stateful yang `sessionStore`-nya penyimpanan seperti itu
  (daravel_mcp),
- batas memori container (cgroup v2 atau v1), atau memori mesin bila tidak
  ada batas, dengan hitungan 256 MiB per isolate (patokan kasar, bukan
  jaminan bahwa semuanya muat). Ini hanya di Linux: di sistem lain `auto`
  tidak mengetahui memorinya. Program lain di mesin itu tidak ikut
  dihitung: tulis angka bila database berjalan di mesin yang sama,
- jumlah isolate yang dijalankan Dart VM pada saat yang sama (flag di
  `DART_VM_OPTIONS`, seperti `--new_gen_semi_max_size`, mengubahnya),
- 8, dan `MAX` dari `auto:MAX`.

Setiap proses tetap mendapat paling sedikit satu isolate HTTP, juga bila
prosesnya lebih banyak daripada prosesor atau memorinya sedikit. Selain
itu, `auto` tidak pernah menjalankan lebih dari itu (`auto:MAX` hanya
menurunkannya): tulis angka bila Anda ingin lebih.
Server mencatat pilihannya beserta alasannya, dan menyebut `(the default)`
bila `APP_ISOLATES` tidak diisi; `dartisan doctor`
menampilkan baris yang sama untuk environment dan `DART_VM_OPTIONS` yang
dibacanya, tanpa opsi yang diberikan ke `serve`:

```text
APP_ISOLATES=auto: 4 HTTP isolates (8 usable processors; held to 4 by 1 GiB of memory). Database pool: 10 each, 40 connections at most.
APP_ISOLATES=auto (the default): 1 HTTP isolate (CACHE_STORE=memory keeps its state in each isolate). Database pool: 10 each, 10 connections at most.
```

`CACHE_STORE` bawaan adalah `process`, dan itu pula yang ditulis
`dartisan new`: isolate-isolate sebuah server berbagi penyimpanan ini,
sehingga `auto` tidak ditahan karenanya (lihat [Cache](background.md#cache)
untuk apa yang berbeda dibanding `memory`). Angka adalah cara keluarnya:
`APP_ISOLATES=1` mempertahankan satu isolate, dan angka apa pun
menjalankan sebanyak itu, dengan warning atau penolakan yang diberikan
penyimpanan-penyimpanan di atas. `CACHE_STORE=memory` bersama
`APP_ISOLATES=1` adalah perilaku 1.29. `serve --isolates=N` menang atas
keduanya, dan `serve --watch` menjalankan satu isolate. Command konsol
membaca `APP_ISOLATES` yang tidak diisi sebagai 1.

Penyimpanan yang baru terlihat setelah aplikasi di-boot (yang didaftarkan
provider, atau penyimpanan `withCacheStore` yang namanya sama dengan
penyimpanan bawaan) diperiksa sesudah boot. Server, juga
`dartisan doctor`, lalu menahan jumlahnya pada 1 tanpa mem-boot aplikasi
sekali lagi, sehingga provider-nya hanya berjalan sekali; apa yang sudah
disesuaikan saat boot untuk jumlah yang dipilih tetap seperti itu (pool
database, isolate hashing, `APP_ISOLATES` yang dibaca `env()`), dan
barisnya menyebutkannya: `(CACHE_STORE=local keeps its state in each
isolate; seen once booted, so the database pool and hashing were sized for
7)`. Begitu juga koneksi default yang baru menjadi SQLite di konfigurasi
(`withDatabaseConnection` atau `withConfig`): `(SQLite: one isolate
writes; seen once booted, …)`, sedangkan angka isolate dengan SQLite di
memori tetap ditolak.

Package yang state-nya disimpan di setiap isolate, atau di setiap proses,
menyatakannya lewat `withIsolateState`, bukan framework yang menyebut
setting-nya:

```dart
builder.withIsolateState(
  (query) {
    final store = query.env.maybeString('WIDGET_STORE');
    return [
      if (query.cacheStoreScope(store) case final scope?
          when scope != StateScope.cluster)
        (
          setting: 'WIDGET_STORE=$store',
          advice: 'WIDGET_STORE=$store keeps widgets in each ${scope.name}. '
              'Use database or redis.',
          scope: scope,
        ),
    ];
  },
  settings: const ['WIDGET_STORE'],
);
```

Apa yang disebutnya dengan `scope: StateScope.isolate` menahan `auto` pada
1, dan dengan angka isolate server mencatat sarannya saat start; dengan
`APP_PROCESSES` di atas 1, proses yang menjalankan proses lain mencatat,
sekali, saran kedua scope, karena proses-prosesnya lalu berbeda
(`dartisan doctor` mencatat yang pertama dan memperingatkan yang kedua).
Check adalah query murni: ia bisa ditanya sebelum boot dari environment
(`query.app` bernilai null), sesudah boot, beberapa kali atau tidak sama
sekali, sesuai setting dan command, jadi ia tidak boleh memulai atau
menyiapkan apa pun. Check yang melempar error menahan server pada satu
isolate, seolah ia menyebut setting milik setiap isolate, dan baris start
menyebutnya beserta error-nya: `(withIsolateState check for WIDGET_STORE
(threw …) keeps its state in each isolate)`. `settings` adalah variabel
yang dijawab check itu: core membaca sendiri `SESSION_DRIVER`,
`SESSION_STORE` dan `MCP_SESSION_STORE` dari environment selama belum ada
check yang menjawabnya, sehingga daravel_session atau daravel_mcp versi
lama, yang tidak mendaftarkan check, tetap ditahan (hanya dari
environment: upgrade keduanya bersama daravel).

Sebelum aplikasi mengandalkan `auto` (`APP_ISOLATES` berapa pun di atas 1),
periksa:

- `ApplicationFactory` yang diberikan ke `serveWith` harus bisa dikirim ke
  worker isolate: fungsi top-level atau static yang tidak menangkap apa pun
  (socket, `ReceivePort`, file yang terbuka), atau worker gagal start.
- Apa yang didaftarkan `main` di luar `createApp` (callback otorisasi
  dashboard, static yang diisi sebelum `serveWith`) hanya ada di isolate
  utama: daftarkan di dalam `createApp`, yang dijalankan setiap isolate.
- Provider berjalan di setiap isolate: timer atau tugas berkala yang
  dimulainya berjalan sekali per isolate, dan singleton atau static
  memegang nilai per isolate. Pakai scheduler, embedded worker, atau
  coordinator service untuk yang harus berjalan sekali.
- Batas berlaku per isolate: `HTTP_MAX_IN_FLIGHT=40` menerima 40 request di
  setiap isolate, 280 dengan tujuh isolate; `DB_POOL_SIZE` juga per isolate
  (bila tidak diisi, `auto` membagi sekitar 40).

`auto` hanya membaca environment, sesudah `.env` diekspansi: `DB_*`,
`HASH_CONCURRENCY`, `SERVER_EMBED_*` dan opsi `serve`, `APP_PROCESSES`,
prosesor dan memori container, serta flag VM. Server dengan `auto` berjalan
sama seperti server yang angka-angka di baris itu ditulis ke
environment-nya, dengan peringatan yang sama. Apa yang dilakukan kode Anda
tidak terlihat: `HashConfig` yang diberikan lewat `withConfig` harus mengisi
sendiri `serverIsolates` dan `embeddedIsolates` dari environment, sama
seperti dengan angka (tanpa itu nilainya 1 dan 0), dan koneksi `withDatabaseConnection` yang menetapkan pool
sendiri tetap memakai pool itu.

Yang berubah, diukur di 8 prosesor:

- Pekerjaan yang ditahan prosesor server menjadi lebih cepat: teks biasa
  5,6×, JSON besar 3×.
- Pekerjaan yang ditahan database tidak: query PostgreSQL yang berat di 7
  isolate dengan 5 koneksi hanya mencapai 65% dari 4 isolate dengan 4
  koneksi. Untuk query cepat yang membebani database, pakai
  `APP_ISOLATES=auto:4` dengan `DB_POOL_SIZE=4`. Untuk query yang
  kebanyakan menunggu (I/O lambat, layanan yang dijangkau lewat database),
  isi `DB_POOL_SIZE` yang lebih besar dan hitung `max_connections` serta
  deploy bergiliran ([Koneksi database](#koneksi-database)).
- Dengan flag VM bawaan, login tidak menjadi lebih cepat: hashing password
  berjalan di isolate tersendiri (`HASH_CONCURRENCY`), yang dengan satu
  isolate HTTP pun sudah memakai semua prosesor. Dengan beberapa isolate
  HTTP, setiap isolate mendapat 2 isolate hashing bila prosesor dan VM
  memungkinkan (di 2 prosesor; di 4 dan 8 prosesor, isolate yang dijalankan
  VM pada saat yang sama hanya menyisakan 1 per isolate). Login tetap
  sebanding di 2 dan 4 prosesor (99–100% dari satu isolate HTTP) dan
  mencapai 91% di 8 prosesor, dengan 7 isolate hashing untuk 8 prosesor.
  `DART_VM_OPTIONS=--new_gen_semi_max_size=128` memberi VM ruang lebih: 2 isolate hashing per isolate dan 106%, dengan 8
isolate HTTP alih-alih 7, tetapi endpoint yang banyak
  melakukan alokasi naik dari 1,98 GB ke 3,56 GB, karena itulah flag ini
  bukan default.
- Selama login membuat semua prosesor sibuk, request lain menunggu giliran.
  Saat banjir login, p99 `/up` naik dari sekitar 4 ms dengan satu isolate
  HTTP menjadi sekitar 7–8 ms dengan `auto` di 2 dan 4 prosesor (di 8 prosesor
  sekitar 5 ms pada keduanya; dengan flag di atas, 10 ms).
- Memori bertambah bersama jumlah isolate, karena itulah memori container
  atau mesin ikut menahan jumlahnya.
- State yang disimpan di setiap isolate terbagi di antara isolate. Karena
  itulah `auto` ditahan pada 1 dengan penyimpanan cache `memory`,
  `CACHE_LIMITER` di memori, `PENNANT_STORE=array`, atau sesi di memori.
  Dengan angka di atas 1, server memberi
  warning saat start dan `dartisan doctor` mencatatnya: nilai yang di-cache di satu isolate tidak
  terlihat oleh isolate lain, dua isolate bisa memegang `Cache.lock()` yang
  sama, dan rate limit yang dihitung di setiap isolate meloloskan klien
  sampai N kali batasnya. Dalam satu proses, pakai `CACHE_STORE=process` dan biarkan
  `CACHE_LIMITER` kosong (coordinator menghitung untuk semua isolate);
  dengan beberapa proses atau mesin, pakai penyimpanan `database` atau
  Redis untuk keduanya.

### Embedded worker dan coordinator service
<!-- sha256:8eada3c3e669 -->

Paket (dan aplikasi) bisa menambahkan isolate sendiri di samping server
HTTP, seperti `serve --embed-queue` menambahkan queue worker, serta sebuah
service di coordinator yang bisa dijangkau setiap worker:

```dart
Application createApp() =>
    Application.configure(basePath: '.')
        .withEmbeddedWorker('indexer', (app, control) async {
          // Its own booted application; its CoordinatorChannel reaches the
          // server's coordinator.
          await for (final message in control.messages) {
            if (message == 'stop') break; // the server is shutting down
          }
          return 0;
        })
        .withCoordinatorService(SearchStatsService.new)
        .create();
```

`dartisan serve --embed-worker=indexer` (bisa diulang, atau
`SERVER_EMBED_WORKERS=indexer`) menjalankannya; nama yang tidak terdaftar
membuat server berhenti saat start dengan error konfigurasi. Isolate-nya
bernama `daravel-<name>` dan mendapat respawn, crash backoff, dan stop yang
sama dengan queue worker; satu-satunya pesan yang dikirim `serve` kepadanya
adalah `stop`. Coordinator service didaftarkan di coordinator
mana pun yang dimiliki proses (coordinator aplikasi sendiri dengan satu
isolate dan di test, coordinator supervisor dengan beberapa isolate),
sehingga worker memanggilnya dengan
`App.make<CoordinatorChannel>().call(name, op, args)`; sebuah
`WorkerAwareService` diberi tahu saat worker isolate keluar, dan
`dartisan coordinator:stats` menampilkannya.

`Supervisor` yang dibuat sendiri menutup coordinator-nya setelah
worker-workernya berhenti. `ownsCoordinator: false` menyerahkannya kepada
pembuatnya yang masih membutuhkannya (`serveWith` menutupnya setelah
embedded worker), dan `onStopping` dipanggil sekali saat stop dimulai
(sinyal, crash loop, start yang gagal, atau pemanggil).

## Koneksi database
<!-- sha256:0fd927955ec5 -->

Setiap isolate membuka pool sendiri berisi `DB_POOL_SIZE` koneksi (default
10, atau `pool=` di `DB_URL`), sehingga sebuah deployment membuka sampai:

```text
instances × APP_PROCESSES × (APP_ISOLATES + embedded worker) × DB_POOL_SIZE
```

koneksi (queue worker dan scheduler embedded, `SERVER_EMBED_QUEUE` /
`SERVER_EMBED_SCHEDULER`, adalah isolate dengan pool sendiri), ditambah
queue worker terpisah, scheduler, migrasi, dan aplikasi Laravel mana pun di
database yang sama. Jaga agar angka itu di bawah sekitar 80% dari
`max_connections` server (default 100 di PostgreSQL, 151 di MySQL dan
MariaDB). `dartisan doctor` menghitung hasil kali satu instance untuk
PostgreSQL, MySQL, dan MariaDB, membandingkannya dengan `max_connections`
server, dan memberi warning di atas 80%.

Dengan `APP_ISOLATES=auto` (atau tidak diisi), `DB_POOL_SIZE` yang kosong disesuaikan untuk
isolate-isolate itu (kecuali koneksi default adalah SQLite): sekitar 40
koneksi dibagi oleh setiap isolate yang memegang pool, 5 sampai 10 per
isolate, jadi lebih dari 40 mulai 9 isolate seperti itu, yang disebutkan
oleh baris start dan `dartisan doctor`. `DB_POOL_SIZE=auto` meminta ukuran
itu juga dengan jumlah isolate berupa angka. Angka di `DB_POOL_SIZE` selalu
menang, dan `pool=` di `DB_URL` menang atas angka itu. Command konsol
membaca `auto` sebagai 10, begitu pula queue worker yang dijalankan Horizon
dalam satu proses; dalam proses `APP_PROCESSES`, worker itu mengambil
angka proses tersebut. Yang
tidak dihitung: koneksi bernama lainnya (masing-masing punya pool sendiri),
queue worker terpisah, dan server lain.

Jika hasil perkaliannya terlalu besar, turunkan `DB_POOL_SIZE` lebih dulu:
sebuah worker jarang butuh koneksi lebih banyak daripada jumlah request yang
sedang menunggu database pada saat yang sama. Jika Anda menjalankan banyak
instance, pasang connection pooler seperti PgBouncer di antara instance dan
PostgreSQL. Deploy yang menjalankan versi baru sebelum versi lama berhenti
dihitung dua kali.

Server yang koneksinya sudah habis menolak koneksi baru (`too many clients
already`, `Too many connections`). Pool yang masih punya koneksi lain tetap
jalan dengan koneksi itu: query menunggu gilirannya, paling lama
`DB_CONNECT_TIMEOUT`, sama seperti saat pool penuh; log mencatatnya sekali
per menit, dan pool mencoba lagi ke server setelah satu detik. Pool yang tidak
punya koneksi sama sekali menjawab `503` dengan `Retry-After`
(`PoolExhaustedException`, yang pesannya menyebut pengaturan mana yang perlu
diubah), dan `/up/ready` gagal, jadi versi baru belum menerima traffic sampai
versi lama melepas koneksinya. Aplikasi tetap bisa start, dan setelahnya tidak
perlu di-restart.

SQLite adalah file, bukan server: SQLite tidak punya batas koneksi, dan bukan
pilihan yang tepat untuk production dengan beberapa isolate (lihat
[Database](database.md#sqlite-atau-postgresql)).

### Kapan pool berisi 20 koneksi menguntungkan
<!-- sha256:fa88f7aed6f6 -->

Hanya dalam satu keadaan: satu isolate, banyak request yang menulis pada saat
yang sama, dan database yang menunggu disk-nya pada setiap commit sementara
core-nya masih longgar. Dengan koneksi yang lebih banyak, lebih banyak commit
ditulis ke disk sekaligus. Kami mengukur request yang masing-masing menambahkan
satu baris, dengan engine native dan PostgreSQL 16 yang `synchronous_commit`-nya
aktif, `DB_POOL_SIZE=20` dibandingkan dengan `10`:

| Isolate | Jumlah seluruh koneksi | Core database | 64 request bersamaan | 16 request bersamaan |
|---|---|---|---|---|
| 1 | 20, bukan 10 | 2 | 13 % lebih banyak request per detik, CPU aplikasi 14 % lebih sedikit | 11 % lebih banyak, CPU 19 % lebih sedikit |
| 1 | 20, bukan 10 | 6 | 12 % lebih banyak, CPU 10 % lebih sedikit | sama banyak, CPU 5 % lebih sedikit |
| 4 | 80, bukan 40 | 2 | 7 % lebih sedikit | sama banyak |
| 4 | 80, bukan 40 | 6 | sama banyak | sama banyak |

Bila commit tidak perlu menunggu disk (`synchronous_commit` dimatikan, semua data
ada di memori), satu isolate melayani 3 sampai 7 % lebih banyak pada 64 request
dan tidak berubah pada 16. Empat isolate justru turun 7 sampai 9 % pada 64
request, dan dengan dua core, 1 % yang paling lambat memerlukan 11 ms, bukan 5:
di situ batasnya adalah core database, dan tambahan koneksi hanya membuat core
itu lebih sering berganti pekerjaan.

Aplikasi yang banyak menyimpan data di MySQL atau MariaDB bisa mendapat lebih
banyak. Request yang sama di MySQL 8.4 dan MariaDB 11.8 dengan pengaturan
bawaannya (kecuali `innodb_use_native_aio=0`, yang diperlukan mesin kami), data
di disk, dua core untuk database, dan 64 request bersamaan:

| Isolate | Jumlah seluruh koneksi | MySQL 8.4 | MariaDB 11.8 |
|---|---|---|---|
| 1 | 20, bukan 10 | 35 % lebih banyak request per detik, CPU aplikasi 21 % lebih sedikit | 19 % lebih banyak, CPU 13 % lebih sedikit |
| 4 | 80, bukan 40 | 14 % lebih banyak | 7 % lebih banyak |

Hasil tiap putaran dengan empat isolate berselisih 5 sampai 15 %, jadi artikan
baris itu sebagai "mungkin sedikit lebih baik". Dua dan tiga isolate tidak kami
ukur, begitu pula update, delete, dan campuran baca-tulis.

Pool yang lebih besar tidak membantu bila hanya sedikit request yang menulis
bersamaan, bila core database sudah sibuk, atau bila isolate-nya banyak sehingga
jumlah koneksinya sudah cukup. Untuk aplikasi yang lebih banyak membaca, kami
tidak punya angkanya. Semua ini diukur di satu mesin dengan satu tabel kecil, dan
bukan janji untuk aplikasi Anda.

Jadi, hitung koneksi semua isolate sekaligus, dan biarkan angkanya apa adanya
kecuali `db_pool_waiting` terus di atas nol padahal core database tidak sibuk.
Bila begitu, coba 20 dengan beban Anda sendiri, dan periksa dulu
`max_connections`. Database yang berada di mesin yang sama juga bisa dihubungi
dengan lebih ringan lewat
[Unix socket-nya](database.md#database-di-mesin-yang-sama).

## Load shedding
<!-- sha256:999408c37afd -->

Tanpa batas, worker yang kelebihan beban mengantrekan setiap request sampai
semuanya timeout bersamaan. Dua batas per worker menolak kelebihannya dengan
`503` dan `Retry-After` 1 sampai 3 detik sebagai gantinya
([Load shedding](deployment.md#load-shedding)):

- `HTTP_MAX_QUEUE_DELAY` (`500ms` di production bila tidak di-set, `0` atau
  `off` mematikannya) menolak siapa yang sudah menunggu worker selama itu
  begitu sebuah [burst](deployment.md#burst-dan-badai) menjadi badai,
  menolak selama query-nya terus menunggu selama itu untuk koneksi database
  dari pool atau tidak mendapatkannya sama sekali, dan bila antrean handler
  yang terus memanjang akan membuat request menunggu selama itu. Ia melihat
  pekerjaan yang berat di CPU atau SQLite dan pool yang terlalu kecil untuk
  bebannya, tanpa penyesuaian; set ke penundaan antrean yang bersedia Anda
  tambahkan ke sebuah respons, lalu ukur.
- `HTTP_MAX_IN_FLIGHT` membatasi request yang menunggu I/O sekaligus; sekitar
  2–4× `DB_POOL_SIZE` untuk worker yang mengakses database.

`HTTP_MAX_CONCURRENCY` tidak menolak apa pun: satu worker menjalankan
handler paling banyak sekian request sekaligus dan sisanya menunggu
giliran, sehingga worker dengan banyak koneksi tetap cepat. Selama tidak
diset, tiap worker menentukan angkanya sendiri, dan hanya selama handler-nya
mengantre untuk koneksi database yang sibuk; handler yang sudah diberi 100
koneksi tidak lagi dihitung, kecuali terhadap batas atasnya. `0` mematikannya
([Konkurensi handler](deployment.md#konkurensi-handler)).

Penolakan yang terus-menerus (`http_requests_shed_total`) berarti server
butuh lebih banyak isolate atau instance, bukan batas yang lebih tinggi.

## Request yang melewati timeout
<!-- sha256:f9b30e7bacf6 -->

Request yang handler-nya belum menjawab dalam `HTTP_REQUEST_TIMEOUT` (30 detik,
atau `timeout(...)` milik route) mendapat `503`. Jawaban itu melepas giliran
handler-nya, tetapi Dart tidak bisa menghentikan handler yang sedang berjalan:
pekerjaannya terus berjalan sampai selesai, memegang koneksi database-nya, dan
masih bisa melakukan commit setelah klien diberi tahu bahwa request-nya gagal.
Namun scope-nya berakhir bersama jawaban itu: service scoped yang sedang dipakai
pekerjaan tersebut dibuang, dan memintanya lagi setelah itu melempar `StateError`.
`HTTP_CANCEL_ON_TIMEOUT=observe`, nilai default, tidak mengubah hal itu, tetapi
membuatnya terlihat:

- Saat timeout, sebuah `warning` dengan id dan route request menyebutkan apa
  yang sedang ditunggu: `GET /reports/{id} timed out after 30.0s and its work
  still runs: waiting on query [pgsql] for 29.4s`. Yang disebut adalah koneksi,
  host, lock, atau job-nya, tidak pernah SQL atau URL-nya.
- `http_request_timeouts_total{mode,waiting_on}` menghitungnya.
- Saat pekerjaan itu akhirnya selesai, `warning` kedua menyebutkan berapa lama
  sesudahnya, dan `http_request_overrun_seconds{mode}` mencatatnya.

| `waiting_on` | Pekerjaan sedang berada di |
| :-- | :-- |
| `query` | sebuah query, atau menunggu koneksi dari pool untuk query itu |
| `transaction` | `DB.transaction` tanpa query yang berjalan: di antara dua query di dalamnya, menunggu koneksi untuk memulai, atau sedang commit |
| `http` | request dari klien `Http`, termasuk percobaan ulangnya |
| `lock` | `Cache.lock(...).block`, sebelum lock didapat |
| `after_commit` | callback yang berjalan setelah commit |
| `sync_job` | job dari antrean `sync` |
| `handler` | bukan salah satu di atas: komputasi, timer, body request, perintah Redis |

Bila ada beberapa sekaligus, yang disebut adalah yang paling menjelaskan:
transaksi hanya disebut bila tidak ada query yang berjalan di dalamnya. `query`
atau `transaction` yang terus muncul mengarah ke database (indeks yang kurang,
row lock) atau ke pool yang terlalu kecil; `http` mengarah ke timeout klien yang
lebih panjang daripada timeout request. Stream atau WebSocket yang tetap terbuka
setelah handler-nya selesai bukan request yang melewati timeout.

Baca body sebelum pekerjaan yang lambat. Body yang belum dibaca siapa pun dilepas
server saat menjawab, sehingga handler yang baru memintanya setelah timeout
mendapat `StateError` yang menjelaskannya, begitu juga `terminate()` milik
middleware. Body yang sudah dibaca sebelumnya tetap ada. Engine native membaca
body sampai `HTTP_NATIVE_INLINE_BODY` bersama request-nya, dan body itu juga
tetap ada.

`HTTP_CANCEL_ON_TIMEOUT=enforce` juga membatalkan pekerjaan itu, sehingga
koneksinya dikembalikan dan ia tidak menulis lagi setelah klien diberi tahu
bahwa request-nya gagal:

| Saat timeout, pekerjaan sedang berada di | Yang terjadi |
| :-- | :-- |
| `DB.transaction`, tanpa query yang berjalan | langsung di-rollback; apa pun yang masih dicoba di dalamnya melempar `OperationCancelledException` |
| sebuah query | PostgreSQL, MySQL, dan MariaDB menghentikannya, transaksinya di-rollback, dan koneksinya kembali ke pool. SQLite menjalankan statement sekaligus, jadi tidak ada yang sedang berjalan saat timeout. Query milik logout (lihat di bawah) atau `CancellationToken.uncancellable` berjalan terus, dalam batas `DB_QUERY_TIMEOUT` |
| menunggu koneksi dari pool | tidak ada yang dijalankan pada koneksi yang didapat kemudian |
| request dari klien `Http`, atau jeda sebelum mencoba lagi | koneksinya ditutup, dan tidak dicoba lagi |
| `Cache.lock(...).block` | berhenti menunggu, dan lock tidak diambil |
| job dari antrean `sync` | job dibatalkan dan gagal, tanpa percobaan ulang |
| callback after-commit | callback berjalan sampai selesai: transaksinya sudah di-commit |
| selain itu | terus berjalan sampai query, lock, atau dispatch berikutnya, yang melempar exception |

Panggilan yang sudah dimulai oleh payment gateway atau driver antrean buatan
Anda sendiri tidak diakhiri oleh pembatalan, jadi beri klien-nya timeout.
Gateway milik `daravel_payments` memakai timeout klien `Http` (30 detik).

Query dihentikan dengan cancel request PostgreSQL, atau dengan `KILL QUERY`
lewat koneksi kedua di MySQL dan MariaDB, sehingga kedua server itu perlu
ruang untuk satu koneksi tambahan saat itu. Di belakang load balancer, koneksi
kedua itu bisa sampai ke server lain: `KILL` hanya dikirim di server yang
menjalankan query-nya. Bila tidak bisa dikirim, atau server tidak menjawab
dalam 5 detik, koneksi query itu sendiri ditutup, pool membuka yang baru, dan
server mungkin menjalankan statement-nya sampai selesai. Query yang sedang
dijalankan sebuah tool MCP tidak dihentikan: transaksinya di-rollback setelah
query itu selesai.

Handler yang menjawab tepat waktu bisa meninggalkan pekerjaan yang tidak
ditunggunya. Yang dimulai pekerjaan itu setelah jawaban tidak lagi dibatasi
waktu request, tetapi request `Http` yang sudah berjalan tetap memakai sisa
waktu request-nya. Query yang sudah berjalan tetap berjalan, paling lama sampai
query timeout; dengan `DB_PGSQL_CLIENT=package`, query itu memakai sisa waktu
request-nya. Mulai pekerjaan seperti itu di `request.defer`, job antrean, atau
`CancellationToken.uncancellable`.

Warning kedua kemudian hanya muncul untuk pekerjaan yang masih berjalan satu
detik atau lebih. Exception yang mengakhiri handler yang dibatalkan tidak
dilaporkan sebagai galat. Middleware global, `terminate()`, dan callback
`request.defer` tetap berjalan seperti pada jawaban lain.

Proyek dari `dartisan new` sudah memiliki `enforce` di `.env`-nya. Untuk proyek
yang lebih lama, `dartisan doctor --production` memberi catatan bahwa nilainya
belum diatur, tanpa menggagalkan pemeriksaan.

Yang sudah ditulis handler di luar transaksi sebelum timeout tetap ada.
Sebelum menyalakan `enforce`, biarkan `observe` berjalan sehari dan periksa
route yang disebutnya: taruh penulisan yang terdiri dari beberapa langkah di
dalam `DB.transaction`, dan pekerjaan yang harus selesai di job antrean.
Panggil `request.cancellation.throwIfCancelled()` di dalam loop panjang milik
Anda sendiri, dan bungkus pembersihan yang memerlukan query dengan
`CancellationToken.uncancellable`. Commit yang sudah dikerjakan database tetap
berhasil, jadi `503` tidak membuktikan bahwa tidak ada yang tertulis.

Logout yang sudah dimulai (`guard.logout()`, `session.invalidate()`,
`Auth.jwtGuard().invalidate()`, method `revoke` milik token guard) dengan
sendirinya berjalan sampai selesai. Client-nya tetap mendapat `503`, dan boleh
logout lagi. Panggil logout di luar `DB.transaction`: di dalamnya, pembatalan
itu me-rollback logout atau menghentikannya di tengah jalan.

## Mendekati batas memori
<!-- sha256:0c5b519f0482 -->

Pada batas memori container-nya (`docker run --memory`, limit Kubernetes,
`MemoryMax=` systemd) kernel mematikan proses: semua isolate beserta semua
request yang sedang berjalan. Server membaca memorinya setiap lima detik
dan, setelah lima pembacaan berturut-turut sejak 80% dari batas itu,
mencatat satu peringatan berisi angkanya. Server juga bisa memulai ulang
dirinya sebelum dimatikan, dan itu Anda yang mengaktifkannya:

| Variabel | Default | Yang terjadi |
| :-- | :-- | :-- |
| `SERVER_MEMORY_WARN_PERCENT` | `80` | Satu peringatan di log; berikutnya baru muncul setelah memori sempat turun lima poin di bawahnya. `0` mematikannya |
| `SERVER_MEMORY_RESTART_PERCENT` | `0` (mati) | Server melakukan drain seperti saat `SIGTERM` ([Graceful shutdown](#graceful-shutdown)) lalu keluar dengan kode 12, seperti `queue:work --memory`. `90` adalah nilai yang baik |
| `SERVER_MEMORY_FAIL_READINESS` | `false` | Sejak peringatan, `/up/ready` menjawab `503` (`/up` tetap `200`); membutuhkan kedua setting di atas |

Yang dihitung adalah yang tidak bisa diambil kembali oleh kernel: memori
cgroup tanpa page cache-nya. Server yang banyak membaca atau menulis file
mengisi cache sampai ke batas, dan itu tidak merugikan apa pun. Angkanya
lebih kecil daripada working set yang ditampilkan `kubectl top`, yang ikut
menghitung cache yang baru dipakai. Dart membiarkan sampah memori sampai
heap-nya cukup besar dan tidak mengetahui batas itu, jadi angka di sebuah
peringatan bisa memuat sampah. Sebelum restart, dan sebelum readiness gagal,
server membersihkannya, paling sering sekali semenit, lalu membaca lagi. Itu
menghentikan isolate sesaat (sekitar 200 ms untuk heap 500 MiB, lebih lama
untuk heap yang lebih besar, dan setelah itu load shedding bisa menolak
request yang sempat menunggu), jadi tidak dilakukan untuk peringatan saja.

**Aktifkan restart bila ada yang menjalankan server kembali**: Kubernetes,
`restart: unless-stopped` atau `on-failure`, `Restart=on-failure` pada
systemd. Tanpa itu, server yang berhenti karena memorinya akan tetap mati;
karena itulah default-nya mati. Dengan satu instance, selama satu kali boot
tidak ada server, sama seperti setelah dimatikan kernel, tetapi request yang
sedang berjalan tetap dijawab. Tidak ada restart, dan readiness pun tidak
gagal:

- dalam lima menit pertama setelah start: batas yang terlalu kecil untuk
  aplikasi akan membuatnya restart terus-menerus;
- selama server sendiri memegang kurang dari separuh memori itu: restart
  tidak membebaskan yang dipegang program lain di container.

Masing-masing dicatat sekali sebagai `no restart`, beserta alasannya. Server
yang naik dari ambang ke batas dalam waktu kurang dari sekitar 25 detik,
yaitu waktu lima pembacaan, tetap dimatikan kernel: sisakan ruang di antara
keduanya.

**Gagalkan readiness hanya bila ada instance lain** di belakang load
balancer yang memeriksa `/up/ready`. Pada satu-satunya instance, peringatan
berubah menjadi gangguan layanan, dan bila semua instance terisi dengan laju
yang sama, semuanya keluar sekaligus. Ini jarang diperlukan: drain itu
sendiri sudah menjawab `503`, dan `SHUTDOWN_DRAIN_DELAY` memberi load
balancer waktu untuk melihatnya. Instance yang bertahan di atas batas
peringatan sekitar satu menit dengan readiness gagal akan restart, juga di
bawah batas restart, karena tanpa request memorinya belum tentu bergerak
lagi. Ia kembali menjawab `200` saat memorinya lima poin di bawah peringatan.

Dengan `APP_PROCESSES`, batas itu milik semua proses bersama-sama.
Supervisor-nya yang memantau, dan alih-alih mengakhiri server ia melakukan
drain pada proses yang memegang memori terbanyak lalu menjalankannya lagi,
sementara yang lain tetap melayani; proses berikutnya baru menyusul setelah
proses itu menerima koneksi lagi dan memori masih terlalu tinggi. Bila
boot-nya macet, proses itu dihentikan dan dicoba lagi
([Deployment](deployment.md#beberapa-proses)); memori tetap dipantau, tetapi
tidak ada proses lain yang diambil sampai proses itu menerima koneksi, dan hal
itu dicatat satu kali di log sebagai `no restart`.
`SERVER_MEMORY_FAIL_READINESS` tidak berpengaruh di sana. Dengan
`APP_ISOLATES`, semua isolate berbagi satu heap, jadi seluruh proses yang
restart.

Tanpa batas sendiri (virtual machine, macOS, Windows) tidak ada yang dibaca:
program lain juga memakai memori mesin itu. Pada server yang dijalankan
systemd, isi `MemoryMax=` agar batasnya ada. Yang memantau adalah
`serveWith` (`bin/server.dart`, `dartisan serve`); aplikasi yang memanggil
`serve()` sendiri tidak. Restart menyembunyikan kebocoran memori, bukan
memperbaikinya: perhatikan `process_resident_memory_bytes` selama beberapa
hari.

## Di belakang reverse proxy
<!-- sha256:a9a20f203c41 -->

Para worker berbagi port, dan sistem operasi menyerahkan setiap *koneksi*
baru ke salah satunya; request di koneksi itu tetap di worker tersebut.
Proxy yang menyimpan satu koneksi berumur panjang ke server akan mengirim
semuanya ke satu worker. Biarkan proxy menyimpan pool koneksi upstream,
beberapa per worker. Dengan nginx:

```nginx
upstream daravel {
    server 127.0.0.1:8000;
    keepalive 64;
}

server {
    location / {
        proxy_pass http://daravel;
        proxy_http_version 1.1;
        proxy_set_header Connection "";
    }
}
```

`http_requests_in_flight{worker="..."}` menunjukkan apakah beban para worker
merata. Bila `HTTP_MAX_CONCURRENCY` menahan mereka di sebuah batas, tambahkan
`http_requests_waiting`: worker dengan batas yang sama bisa punya antrean yang
berbeda panjangnya.

### Request id dan trace context
<!-- sha256:ac86bbf08a9a -->

Setiap request punya id, `request.id`: 24 karakter heksadesimal yang
dibuat server. Kernel menaruhnya di konteks log request sebagai
`request_id`, dan `RequestIdMiddleware` mengirimkannya kembali sebagai
`x-request-id`. Header `X-Request-Id` dari klien tidak dibaca.

Proxy yang membuat id sendiri (`$request_id` nginx, milik load balancer)
dapat menyerahkan id-nya, sehingga baris log proxy dan aplikasi memakai
satu id yang sama. Isi `REQUEST_ID_TRUST_HEADER` dengan header tempat
proxy mengirim id itu, dan percayai proxy dengan `TrustProxiesMiddleware`:

```nginx
proxy_set_header X-Request-Id $request_id;
```

```env
REQUEST_ID_TRUST_HEADER=X-Request-Id
```

Id itu hanya diambil:

- dari peer yang dipercaya `TrustProxiesMiddleware` (`proxies`-nya, atau
  `trustAll`), pemeriksaan yang sama dengan `X-Forwarded-*`. Dari peer
  lain header itu diabaikan, sehingga klien tidak dapat memilih id untuk
  baris lognya sendiri. Proxy harus mengisi header itu sendiri, menimpa
  kiriman klien, seperti yang dilakukan `proxy_set_header`.
- bila header datang sekali, berisi 8 sampai 128 karakter
  `A-Za-z0-9._-`. 32 karakter heksadesimal nginx dan UUID memenuhinya.
  Nilai dengan spasi, koma (daftar, dari dua proxy), karakter kontrol,
  atau karakter lain, maupun header yang dikirim dua kali, membuat id
  server tetap dipakai, dan nilai itu tidak dicatat di log.

Sejak itu id proxy menjadi `request.id`: `x-request-id` pada response,
`request_id` pada baris log request dan pada access log.
`TrustProxiesMiddleware` yang menggantinya, karena server membuat id-nya
sebelum middleware mana pun berjalan dan hanya middleware itu yang tahu
peer mana yang dipercaya; test client, yang tidak melewati server,
berperilaku sama. Baris log yang ditulis sebelum `TrustProxiesMiddleware`
berjalan membawa id server, jadi tetap jadikan ia global middleware
pertama. `request_id` yang ditaruh aplikasi sendiri di konteks log
sebelum itu tetap dipakai.

Request dengan header W3C `traceparent` yang valid
([Trace Context Level 1](https://www.w3.org/TR/trace-context-1/)) termasuk
dalam sebuah trace. `request.traceContext` menyimpannya, dan konteks log
request mendapat tiga key lagi, dengan nama dari OpenTelemetry:

| Key | Nilai |
| :-- | :-- |
| `trace_id` | Trace-nya, dari `traceparent`: 32 karakter heksadesimal |
| `parent_span_id` | Span pemanggil, `parent-id` dari `traceparent`: 16 karakter heksadesimal |
| `span_id` | Span server ini untuk request tersebut: 16 karakter heksadesimal, baru untuk setiap request |

`traceparent` dibaca dengan ketat: versi `00` dengan tepat empat field-nya,
atau versi lebih baru yang dibaca pada 55 karakter pertamanya (`ff`
ditolak); hanya heksadesimal huruf kecil; trace id dan parent id yang
tidak semuanya nol; header sekali. Selain itu diabaikan, dan request
tidak punya trace context: server tidak memulai trace sendiri. Dari trace
flags hanya satu yang didefinisikan versi `00` yang disimpan, sampled
(`traceFlags` bernilai `0` atau `1`, dan `sampled`): bit lainnya dibuang,
sehingga tidak pernah diteruskan.

`tracestate` hanya dibaca bersama `traceparent` yang valid, header-header
nya digabung berurutan, sebagai `request.traceContext?.traceState`.
Key-nya dibaca seperti di [Level 2](https://www.w3.org/TR/trace-context-2/),
superset dari Level 1: huruf kecil atau angka, lalu hingga 255 karakter
`a-z0-9_-*/@`. Nilai itu hanya disimpan bila berupa daftar valid dengan
paling banyak 32 anggota, dan paling banyak 512 karakter, panjang yang
diminta spesifikasi untuk diteruskan setiap vendor: itu batas Daravel,
bukan aturan spesifikasi, dan daftar yang lebih panjang dibuang
seluruhnya, tidak dipotong. Nilai itu tidak pernah dicatat di log, karena
setiap vendor tracing menulis apa saja di dalamnya.

`traceparent` dibaca dari pemanggil mana pun, bukan hanya dari proxy
tepercaya, seperti yang diminta spesifikasi dari layanan dalam sebuah
trace. Id-nya menyatakan trace mana yang memuat request dan tidak memberi
hak apa pun, dan hanya heksadesimal huruf kecil yang sampai ke baris log,
sehingga header itu tidak dapat menulis hal lain ke dalamnya. Klien tetap
dapat mengaku berada di trace mana pun: baca `trace_id` sebagai petunjuk
korelasi, bukan bukti asal request. Proxy di depan dapat membuang header
itu bila klien tidak boleh bergabung ke trace (nginx:
`proxy_set_header traceparent "";`).

Daravel belum mengirim `traceparent` pada panggilan `Http` keluar atau
membawanya ke job antrean; itu ditinggalkan untuk perubahan berikutnya.
Sampai saat itu, teruskan `request.traceContext` secara manual di tempat
yang membutuhkannya.

## Yang dipantau
<!-- sha256:28c8b7e6604d -->

Aktifkan `/metrics` (`METRICS_ENABLED=true`, dengan `METRICS_TOKEN` di
production) dan scrape dengan Prometheus. Di bawah supervisor, angka dari
setiap worker digabungkan, termasuk angka embedded worker (queue worker,
scheduler, `withEmbeddedWorker`); sejak 1.37.0 juga saat server hanya punya
satu isolate.

| Metrik | Perhatikan |
| :-- | :-- |
| `http_request_duration_seconds` | p99 per route (`histogram_quantile(0.99, ...)`): latensi yang dirasakan user, tanpa waktu menunggu giliran handler (`http_requests_waiting`, bila `HTTP_MAX_CONCURRENCY` membatasi worker) |
| `http_requests_shed_total{worker}` | laju yang terus-menerus: server kelebihan beban |
| `http_responses_uncompressed_total{reason}` | laju yang terus-menerus: `CompressResponseMiddleware` membiarkan body 1 MiB atau lebih tanpa kompresi, sehingga server mengirim lebih banyak byte dari biasanya, karena tidak ada isolate worker yang bebas pada waktunya (`wait`, `HTTP_COMPRESS_OFFLOAD_WAIT`) atau `Concurrency.maxQueue` tercapai (`queue_full`); lihat [Kompresi](responses.md#caching-dan-kompresi) |
| `http_request_timeouts_total{mode,waiting_on}`, `http_request_overrun_seconds{mode}` | laju yang terus-menerus: request yang dijawab `503` saat timeout sementara pekerjaannya terus berjalan, menurut apa yang ditunggunya, dan berapa lama pekerjaan itu masih berjalan; lihat [Request yang melewati timeout](#request-yang-melewati-timeout) |
| `http_client_breaker_state{service,state}`, `http_client_breaker_refused_total{service,reason}` | dengan `Http.breaker`: laju penolakan yang terus-menerus, karena sebuah layanan eksternal terus gagal (`open`) atau `maxConcurrent` panggilan sedang berjalan (`full`). Statusnya adalah jumlah worker isolate yang tidak memanggil layanan itu; sebuah worker baru keluar dari `open` saat panggilan berikutnya mencoba layanan itu, jadi dengan sedikit traffic status itu bertahan setelah layanan pulih; lihat [Saat sebuah layanan mati](http-client.md#saat-sebuah-layanan-mati) |
| `http_response_write_failures_total{worker}` | laju yang terus-menerus: response yang tidak dapat ditulis utuh (stream yang tidak sesuai dengan panjang yang dideklarasikannya, sumber yang gagal, pada `dart:io` klien yang diputus setelah `HTTP_SEND_TIMEOUT`), masing-masing dicatat sebagai `Failed to write response` |
| `http_server_uncaught_errors_total{worker}` | nilai apa pun di atas nol: error yang tidak ditangkap oleh apa pun di dalam server, dicatat pada level `error` sebagai `Uncaught error in the server's zone` beserta stack trace-nya (paling banyak satu baris per detik, yang menyebutkan berapa banyak lagi yang datang sejak baris terakhir); server tetap melayani. Termasuk error dari timer atau subscription stream yang dimulai provider saat server mem-boot aplikasi; error selagi boot masih berjalan justru menggagalkan start, dan `OutOfMemoryError` atau `StackOverflowError` mengakhiri worker |
| `http_requests_in_flight{worker}` | satu worker jauh lebih sibuk daripada yang lain: distribusi koneksi (lihat di atas) |
| `http_requests_waiting{worker}` | nilai yang terus di atas nol: request menunggu giliran handler (`HTTP_MAX_CONCURRENCY`). Wajar saat beban tinggi dengan batas; waktu tunggunya masuk ke waktu di access log, bukan ke `http_request_duration_seconds`, dan request itu tidak terhitung di `http_requests_in_flight` |
| `http_handler_limit{worker}` | batas yang diterapkan tiap worker. Dengan `HTTP_MAX_CONCURRENCY=auto` nilainya 65536 (atau batas atas yang Anda berikan) selama tidak ada yang ditahan, dan lebih rendah selama handler mengantre untuk koneksi pool yang sibuk: mendekati ukuran pool itu, ditambah handler yang menunggu hal lain. Nilai yang bertahan rendah berarti database sudah di batasnya, atau pool terlalu kecil |
| `http_requests_total{status}` | porsi `5xx` |
| `process_resident_memory_bytes` | pertumbuhan terus-menerus selama berjam-jam atau berhari-hari |
| `health_check_up{check,critical,worker}` | `0`: sebuah pengecekan `/up/ready` gagal saat terakhir dijalankan. Dengan `critical="false"` (Redis sebagai cache) readiness tetap `200`, jadi di sinilah kegagalannya terlihat |
| `db_pool_waiting{connection,worker}`, `db_pool_wait_seconds{connection}` | angka yang terus di atas nol, atau p99 tunggu yang naik: query menunggu salah satu dari `DB_POOL_SIZE` koneksi worker. Bersama `db_pool_connections{state="in_use"}` yang mendekati ukuran pool, pool terlalu kecil untuk bebannya atau database terlalu lambat; baca [Koneksi database](#koneksi-database) sebelum menaikkannya |
| `db_pool_connections{connection,state,worker}` | `in_use` dibandingkan `DB_POOL_SIZE`; `idle` (hanya MySQL dan MariaDB: pool PostgreSQL tidak memberi tahu berapa koneksi yang dibukanya) yang tetap tinggi di setiap worker: pool lebih besar dari yang dibutuhkan |
| `db_pool_reads_sent_again_total{connection}` | hanya bila query baca pendek berbagi koneksi (default-nya begitu dengan engine native): query baca ini dijalankan dua kali. Lonjakan berarti PostgreSQL mengakhiri koneksi (restart, failover, `pg_terminate_backend`); angka yang terus bertambah berarti query baca yang biasanya pendek kadang lambat atau menunggu lock, lalu dihentikan demi yang antre di belakangnya; baca [Database](database.md#query-baca-pendek-yang-berbagi-koneksi) |
| `cache_operations_total{store,result}` | porsi miss (`rate(...{result="miss"}[5m]) / rate(...{result=~"hit\|miss"}[5m])`) yang naik: key kedaluwarsa terlalu cepat atau di-flush, dan pekerjaan di baliknya berjalan lagi |
| `db_statement_cache_misses_total{connection}` | di MySQL dan MariaDB, laju yang terus-menerus: hot path memakai lebih banyak statement daripada yang disimpan koneksi (`DB_STATEMENT_CACHE_SIZE`); baca [Database](database.md#prepared-statement-di-mysql-dan-mariadb) sebelum menaikkannya |
| `log_lines_dropped_total` | kenaikan apa pun: stdout, stderr, atau file log tertinggal atau gagal (pipe yang tidak dibaca, disk penuh), sehingga baris log dibuang alih-alih memblokir worker atau memenuhi memorinya |
| `shadow_replays_dropped_total`, `shadow_replays_failed_total` | dengan replay shadow `withUpstream`: laju replay yang dilewati yang terus-menerus (naikkan `UPSTREAM_SHADOW_MAX_CONCURRENCY` atau turunkan sample rate) atau replay yang tidak dijawab Laravel |
| `coordinator_messages_total` | lajunya (`rate(...[1m])`) yang ikut naik bersama trafik: setiap worker bertanya ke coordinator, yang menjawab di event loop supervisor |
| `coordinator_call_duration_seconds{service}` | p99 di atas sekitar 2 ms: rate limit, baca cache process, dan lock menunggu coordinator |
| `coordinator_rejected_total`, `coordinator_in_flight_peak` dibandingkan `coordinator_max_queue` | penolakan apa pun, atau puncak yang mendekati batas |
| `coordinator_call_timeouts_total{service}` | laju yang terus-menerus |
| `metrics_series_dropped_total{metric}` | nilai apa pun di atas nol: sebuah label dari metrik itu menerima nilai yang tidak terbatas |
| `coordinator_queue_lag_seconds`, `coordinator_queue_lag_peak_seconds` | di atas sekitar 25 ms: pesan menunggu selama itu di event loop coordinator (termasuk service sinkron seperti rate limit dan lock, yang tidak dihitung `coordinator_in_flight`), dan rate limit, yang menunggu 50 ms, mulai dihitung per isolate |
| `coordinator_expired_total` | laju yang terus-menerus: coordinator membuang percobaan rate limit, pengambilan lock, serta baca dan tulis cache `process` yang pemanggilnya sudah timeout, alih-alih mengerjakannya padahal tidak ada lagi yang menunggu |
| `coordinator_health{state}` | `lagging` atau `saturated` lebih dari sesaat: lihat [Seberapa banyak yang dipikul coordinator](#seberapa-banyak-yang-dipikul-coordinator) |
| `coordinator_deferred`, `coordinator_shed_total{service}` | panggilan yang sedang ditahan coordinator (panggilan cache dan presence selama ia jenuh; broadcast, publish metrik, dan laporan worker selama ia tertinggal), dan panggilan yang ditolak selama ia jenuh |

Setiap metrik menyimpan paling banyak `METRICS_MAX_SERIES` set label per
worker (10 000 secara default, `0` berarti tanpa batas). Update untuk set
label baru di atas batas itu dihitung di series `{overflow="true"}` dari
metrik tersebut dan di `metrics_series_dropped_total`, sehingga label yang
diisi dari input user (sebuah path, sebuah id user) hanya memakan satu
series, bukan satu per nilai di setiap worker dan di coordinator. Label
`method` pada metrik HTTP bernilai `GET`, `HEAD`, `POST`, `PUT`, `PATCH`,
`DELETE`, `OPTIONS` atau `other`, karena client dapat mengirim token apa
pun sebagai method. Di bawah supervisor, setiap worker mengirim angkanya
saat angka itu berubah (dan setiap 15 detik apa pun yang terjadi), begitu
pula embedded worker di samping server mana pun, dan series dari semuanya
dijumlahkan: beri gauge milik Anda yang bukan total sebuah label `worker`.
Tanpa label itu, gauge yang diisi 100 oleh setiap isolate menampilkan 300
dengan satu isolate dan dua embedded worker, sama seperti dengan tiga
worker. Histogram perlu bucket yang sama di setiap isolate: jika berbeda,
yang ditampilkan adalah bucket milik salah satunya, dan bucket yang tidak ada di
sebuah isolate bisa menghitung terlalu sedikit. Worker yang dijalankan ulang,
embedded maupun di bawah supervisor, mulai menghitung dari awal, dan yang sudah
dihitung worker sebelumnya hilang dari jumlahnya. Prometheus menganggap jumlah
yang turun sebagai reset, sehingga `rate()` dan `increase()` bisa menampilkan
lonjakan semu pada saat itu, atau melewatkan hitungan di sekitarnya.

`dartisan coordinator:stats --url=http://127.0.0.1:8000/metrics` membaca
angka-angka ini dari server yang sedang berjalan dan memberi saran:
pakai cache store untuk rate limiter (`CACHE_LIMITER=database`), simpan
key cache process yang sering dibaca di setiap worker sebentar
(`CACHE_PROCESS_L1_TTL=1s`), atau pindahkan state itu ke Redis
(`withRedis()`).

Seri pool mencakup pool milik masing-masing worker: `db_pool_connections`
dan `db_pool_waiting` membawa worker-nya (`sum without (worker) (...)`
adalah prosesnya, dan bagian `max_connections` server yang dipegangnya),
sedangkan `db_pool_wait_seconds` dan `cache_operations_total` dijumlahkan
atas semua worker. Di PostgreSQL seri itu dihitung selama `/metrics`
aktif, saat setiap query meminta koneksinya sendiri dari pool untuk
melihat waktu tunggunya (handler request sudah melakukannya di bawah
`HTTP_MAX_CONCURRENCY=auto`). Sebuah statement berperilaku sama di kedua
cara: statement yang membiarkan transaksi terbuka, seperti
`DB.unprepared('BEGIN')`, gagal dengan error dari pool dan koneksinya
ditutup sehingga transaksinya di-rollback; pakai `DB.transaction`. MySQL
dan MariaDB selalu menghitungnya. Pool
yang belum dibuka, dan SQLite yang tidak punya pool, tidak menampilkan
seri. Koneksi yang dibuka setiap instance dan setiap klien lain tetap
paling baik dipantau dari sisi database (`pg_stat_activity` di
PostgreSQL), dibandingkan dengan rumus di atas.

### Seberapa banyak yang dipikul coordinator
<!-- sha256:d2853b592253 -->

Satu proses punya satu coordinator, di event loop supervisor, dan
coordinator itu menjawab setiap isolate proses tersebut satu pesan demi
satu pesan: rate limit yang dihitungnya (`CACHE_LIMITER` tidak di-set),
setiap pembacaan, penulisan, dan lock dari cache store `process`, id token
`auth.jwt` yang dicabut dan disimpan di sana, presence channel dan
broadcast antar-isolate, serta metrik dan laporan setiap worker. Yang
sanggup dijawabnya ditentukan oleh satu event loop itu, bukan oleh jumlah
isolate: `APP_ISOLATES` melipatgandakan pesan yang sampai kepadanya, bukan
kapasitasnya, dan `APP_ISOLATES=auto` menjalankan lebih banyak isolate di
mesin yang lebih besar. Dengan `CACHE_STORE=process`, setiap panggilan
cache dari setiap isolate menjadi satu pesan lagi; memindahkan cache dari
`memory` ke `process` mengirim lebih banyak lewat coordinator. Lease mengambil sebagian besar
beban rate limit yang lebih besar darinya (worker menghitung sekumpulan
percobaan sendiri), dan `CACHE_PROCESS_L1_TTL` mengambil pembacaan key
cache yang sering dibaca; limit kecil dan penulisan tetap sampai kepadanya
satu per satu.

Saat tertinggal, coordinator memberitahukannya dan melayani panggilan yang
mendesak lebih dulu. Ia mengukur lag event loop-nya sendiri setiap 100 ms
(`coordinator_queue_lag_seconds`): mulai `COORDINATOR_LAG_WARN_MS` (5 ms)
tiga kali berturut-turut ia `lagging`, dan mulai `COORDINATOR_LAG_SHED_MS`
(50 ms), atau dengan 10 000 panggilan yang ditahan, ia `saturated`
(`coordinator_health{state}`); kedua pengaturan itu berlaku untuk server
dengan lebih dari satu isolate. Lock, rate limit, id token yang dicabut,
dan scrape `/metrics` dijawab seketika di setiap keadaan. Pembacaan dan
penulisan cache `process` serta presence channel ditahan selama ia jenuh,
dan broadcast, publish metrik, serta laporan worker selama ia tertinggal;
`coordinator_deferred` menghitung panggilan yang sedang ditahan, dari
kedua jenis itu, dan angka 10 000 adalah jumlah keduanya. Selama ia jenuh,
broadcast, publish, dan laporan itu ditolak
(`coordinator_shed_total{service}`), dan worker, yang diberi tahu
keadaannya, langsung menggagalkannya alih-alih mengirimnya
(`coordinator_short_circuit_total{service}`), sehingga kejenuhan yang lama
lebih terlihat di sana daripada di `coordinator_shed_total`. Percobaan
rate limit, pengambilan lock, serta baca atau tulis cache `process` yang
pemanggilnya sudah menyerah dibuang (`coordinator_expired_total`). Panggilan rate limit yang tidak
dijawab coordinator dalam 50 ms dihitung di isolate yang memintanya,
dengan warning (`Rate limiter could not count an attempt`, paling banyak
satu per detik); limit yang fail closed menolaknya. `dartisan
coordinator:stats` menampilkan lag antrean, panggilan yang kedaluwarsa dan
ditolak, serta round trip setiap service untuk server yang sedang
berjalan, beserta sarannya; baca `coordinator_health`,
`coordinator_deferred`, dan `coordinator_shed_total` di `/metrics`.

Panggilan cache yang ditolak coordinator karena antreannya penuh, atau
yang tidak dijawabnya tepat waktu, berakhir dengan error berjenis
`CacheUnreachableException`: request mendapat `503` dengan `Retry-After`.
`Cache.remember` dan `Cache.flexible` menghitung nilainya sendiri, mungkin
bersamaan dengan pemanggil lain, dan menyimpannya kalau saat itu coordinator
sudah menjawab lagi. `Cache.get` biasa menghasilkan error, bukan miss, supaya
server yang sudah kewalahan tidak mengirim setiap pembaca ke database.

Jadi, saat coordinator tertinggal atau jenuh lebih dari sesaat, atau
`coordinator_expired_total` dan `coordinator_shed_total` terus naik,
pindahkan state itu darinya alih-alih menambah isolate: `CACHE_LIMITER`
dan `CACHE_STORE` di Redis (atau `database`), yang dijangkau setiap
isolate dan proses sendiri-sendiri. Beberapa proses (`APP_PROCESSES`)
masing-masing punya coordinator, tetapi tetap membutuhkan store itu,
begitu pula [beberapa replika](deployment.md#beberapa-replika).

### Bertanya ke server yang berjalan: `doctor --live`
<!-- sha256:c2302bec29a9 -->

`dartisan doctor --live` meminta server yang berjalan di mesin ini
mendiagnosis dirinya sendiri, lalu mencetak temuannya beserta apa yang
perlu dilakukan, satu pengecekan per baris, seperti `doctor`. Hasil
keluarnya 1 bila ada pengecekan yang gagal. Setiap jawaban mencakup:

- memori: RSS proses, dibandingkan dengan batas memorinya (cgroup v2 atau
  v1), bila ada;
- readiness: setiap pengecekan `/up/ready`, termasuk error-nya (peringatan,
  bukan error, untuk pengecekan yang tidak kritis). Untuk setiap
  error di jawaban ini, server mengambil baris pertama, menyensor URL
  dan DSN, lalu membatasi hasilnya hingga 300 karakter termasuk elipsis;
- koneksi database default: sebuah `SELECT 1`, waktu tunggunya untuk
  koneksi dari pool, dan ukuran pool;
- queue: job yang menunggu di queue default pada koneksi default, dan di
  queue dari `--queues=emails,reports` (paling banyak 20);
- isolate: lag event loop setiap worker (paling lama event loop itu
  tertahan dalam satu atau dua menit terakhir), kapan worker itu terakhir
  melapor, dan error terakhirnya (waktu, pesan, dan tipe error, masing-masing
  satu baris). URL dan DSN di dalamnya disensor, tetapi teks lain tidak:
  pesan error yang mengutip rahasia (sebuah key, token di header yang
  dicetaknya) menampilkannya di sini. Jawaban yang tidak memuat semua
  isolate, karena coordinator tidak menjawab atau karena isolate yang
  melapor lebih sedikit daripada yang dijalankan proses, menyebutkannya
  dalam peringatan, dan command lalu ditutup dengan "the answer is
  incomplete", bukan "All checks passed";
- `/metrics`, dibaca baik `METRICS_ENABLED` menyajikannya atau tidak: saran
  coordinator dari `coordinator:stats`, request yang ditolak load shedding,
  baris log dan label set yang dibuang, dan worker dengan request in-flight
  tiga kali median. Hanya `METRICS_ENABLED=true` yang menghitung request
  HTTP. Dengan `METRICS_ENABLED=false` dan beberapa isolate, angkanya
  hanya milik isolate yang menjawab, seperti disebutkan sebuah peringatan:
  isolate lain hanya menerbitkan angkanya saat metrics menyala.

Sebagian besar baris tabel di atas sesuai dengan salah satu pengecekan ini.

Endpoint ini mati kecuali `DOCTOR_LIVE_TOKEN` diset di environment server.
Token itu minimal 32 karakter (`openssl rand -hex 32`); yang lebih pendek
menghentikan boot. Bila token diset, setiap isolate mengukur lag event
loop-nya dan menyimpan 20 error terakhirnya. `GET /_daravel/doctor` hanya
menjawab request yang datang langsung dari mesin ini:

- alamat socket itu sendiri adalah alamat loopback. Alamat client yang
  dilaporkan trusted proxy tidak dibaca;
- `Host`-nya nama loopback (`localhost`, `127.0.0.1`, `[::1]`). Request
  tanpa `Host`, atau dengan `Host` kosong, tidak dijawab;
- request itu tidak melewati proxy: tidak ada header `Forwarded`,
  `X-Forwarded-*`, `X-Real-IP`, `CF-Connecting-IP`, atau yang serupa;
- `Authorization: Bearer <DOCTOR_LIVE_TOKEN>`, dibandingkan dalam waktu
  konstan.

Request yang gagal di salah satu dari tiga syarat pertama mendapat jawaban
yang sama dengan request untuk path yang tidak dilayani apa pun, dengan
token atau tanpa token: 404 yang sama, dengan method apa pun, tanpa `405`
atau `Allow`. Request langsung dari mesin ini dengan token yang salah
mendapat 401. Endpoint ini bukan route: ia menjawab sebelum routing dan
middleware lain, dan tidak muncul di `route:list`. Proxy di mesin yang sama juga tersambung dari
alamat loopback, jadi token itulah yang menahan request yang diteruskan
proxy. Pengecekan lainnya memastikan token yang bocor saja tidak cukup dari
luar. Tetap blokir path ini di proxy tersebut: `respond /_daravel/* 404` di
Caddyfile, `location /_daravel/ { return 404; }` di nginx. Load shedding
tidak pernah menolak, dan `HTTP_MAX_CONCURRENCY` tidak pernah menahan,
request yang datang langsung dari mesin ini seperti di atas, sama seperti
`/up`. Request lain untuk path ini ditolak atau ditahan seperti request
lainnya, jadi server yang kelebihan beban tidak memberi tahu dari luar
apakah endpoint ini menyala.

Command ini membaca `DOCTOR_LIVE_TOKEN` dan `APP_PORT` dari `.env` yang
sama dengan server. Command ini bertanya ke setiap proses `APP_PROCESSES`,
di port masing-masing, dihitung dari `APP_PORT`, atau setelah sebuah
[swap](deployment.md#berganti-ke-rilis-baru) di port yang disebut server yang
berjalan sebagai tempatnya melayani sekarang
(`storage/framework/server-<port>.json`). `--url=http://127.0.0.1:8001` dan
`--token=...` menggantikannya, dan `--json` mencetak jawabannya apa adanya, dengan kode
keluar yang sama: 1 bila ada pengecekan yang gagal. Token yang berisi
baris baru, karakter kontrol lain, atau karakter non-ASCII ditolak
sebelum apa pun dikirim, dan tidak pernah dicetak. Utamakan
`DOCTOR_LIVE_TOKEN` di environment daripada `--token`, yang bisa dilihat
pengguna lain di mesin ini dalam daftar proses. Command ini menolak `--url`
yang tidak berada di mesin ini, dan `localhost` kecuali setiap alamat
hasil resolve-nya adalah alamat loopback. Setelah itu command ini
terhubung ke alamat-alamat tersebut, juga lewat https, tanpa me-resolve
nama itu lagi. Command ini tidak mengikuti redirect, jadi token tidak
pernah dikirim ke tempat lain, dan mencetak URL tanpa user info maupun
query-nya. Di dalam container, jalankan di dalamnya:
`docker compose exec app bin/dartisan doctor --live`.

## Graceful shutdown
<!-- sha256:3a98a87f32b4 -->

Saat menerima `SIGTERM` (atau `SIGINT`), server berhenti menerima koneksi,
`/up` menjawab `503` sehingga load balancer berhenti mengirim trafik,
WebSocket yang terbuka ditutup dengan "going away" agar client menyambung
ulang ke tempat lain, dan request yang sedang berjalan selesai dalam
`SHUTDOWN_TIMEOUT` (default 30 detik). Di bawah supervisor setiap worker
melakukan drain, dan worker yang masih berjalan dua detik setelah itu
dihentikan paksa.

Server HTTP berhenti setelah request terakhir yang sedang berjalan dijawab,
dan proses berakhir setelah embedded worker (di bawah) juga berhenti. Itu
bisa memakan seluruh `SHUTDOWN_TIMEOUT`, berapa pun `HTTP_REQUEST_TIMEOUT`:
satu client yang tidak membaca responsnya sudah cukup. Beri masa tenggang
orchestrator lebih lama daripada `SHUTDOWN_TIMEOUT`, dan di bawah supervisor
tambah dua detik:

- Kubernetes menunggu 30 detik secara default
  (`terminationGracePeriodSeconds`), sama dengan timeout default: naikkan,
  atau turunkan `SHUTDOWN_TIMEOUT`.
- `docker stop` dan Compose menunggu 10 detik secara default
  (`stop_grace_period`); `docker-compose.yml` dari `dartisan new` memakai
  35 detik.
- Cloud Run menghentikan container 10 detik setelah `SIGTERM`, jadi pakai
  `SHUTDOWN_TIMEOUT=8s` di sana.
- Dengan systemd, jaga `TimeoutStopSec` tetap di atasnya.

Setelah request terakhir, server melepas semua yang dipegang aplikasi
(provider, hook `withShutdown`, koneksi). Bila yang menghentikannya sinyal,
atau batas memorinya sendiri, pelepasan itu beserta apa yang dilakukan `main`
Anda setelah `serveWith` mendapat waktu `SHUTDOWN_TIMEOUT` ditambah dua
detik. Setelah itu proses diakhiri, dan log menyebut langkah mana yang masih
berjalan, atau bahwa sesuatu dari aplikasi (timer, listener, koneksi yang
terbuka) menahan prosesnya. Jalankan timer dengan `runDetached`, atau
batalkan di `shutdown` provider-nya, maka ia tidak menahan penghentian.

Proxy atau load balancer yang memeriksa `/up/ready` baru menyadari `503`
pada pemeriksaan berikutnya, dan sementara itu masih membuka koneksi;
koneksi yang menunggu di backlog port saat port ditutup akan di-reset,
yang dicoba ulang oleh nginx dan Caddy untuk `GET` tetapi tidak untuk
`POST`. `SHUTDOWN_DRAIN_DELAY` (default tidak ada) membuat port tetap
menerima koneksi selama itu lebih dulu, dengan readiness gagal dan setiap
respons memakai `Connection: close`: isi dengan interval pemeriksaannya
(swap pada [Beberapa proses](deployment.md#berganti-ke-rilis-baru),
readiness probe Kubernetes). Waktunya diambil dari waktu yang dimiliki
request yang sedang berjalan dalam `SHUTDOWN_TIMEOUT`, jadi paling lama
setengahnya (yang lebih panjang dipotong, dengan peringatan saat start).
Embedded worker sudah berhenti selama delay itu. Delay ini ditujukan untuk
penghentian dan swap: isolate worker yang dijalankan ulang supervisor
dengan sendirinya juga melakukan drain dengannya, dan selama itu
`/up/ready` menjawab `503` dari isolate tersebut dan `200` dari
saudaranya di port yang sama, sehingga probe melihat readiness
naik-turun.

Embedded worker (`serve --embed-queue`, `--embed-scheduler`,
`--embed-worker`) diminta berhenti begitu server mulai drain (saat sinyal
datang, saat aplikasi meminta berhenti, atau saat supervisor menyerah
setelah crash loop), selagi server menjawab request yang sedang berjalan,
dan mendapat `SHUTDOWN_TIMEOUT` yang sama: queue worker menyelesaikan job
yang sedang berjalan, dan worker yang masih berjalan saat timeout habis
dimatikan. Proses berakhir setelah keduanya selesai, yang bisa terjadi
setelah respons terakhir, jadi grace period di atas `SHUTDOWN_TIMEOUT` juga
mencakup mereka. Job yang di-dispatch sebuah request selama server drain
bisa tetap di queue sampai diambil worker (milik proses lain, atau milik
proses ini begitu berjalan lagi). Di bawah supervisor, `Application.restart`
mengganti worker HTTP yang memintanya dan membiarkan embedded worker tetap
berjalan. Di Windows, parent
yang dijalankan dengan `APP_PROCESSES` langsung mengakhiri child
process-nya, tanpa drain ini.

## Padanan Laravel
<!-- sha256:a53d20e67cce -->

Bagian lain dari Laravel yang ikut didukung, beserta API yang bisa dicari di pub.dev.

| Laravel | Daravel | API | Catatan |
| :-- | :-- | :-- | :-- |
| `php artisan down --secret / up` | `dartisan down --secret / up` | `PreventRequestsDuringMaintenance` | File storage/framework/down yang sama; cookie bypass `daravel_maintenance`. |
| `Log::info($message, $context)` | `Log.info(message, context)` | `Log.info` |  |
| `Log::withContext([...])` | `Log.withContext({...})` | `Log.withContext` |  |
