<!-- source: horizon.md -->
<!-- sha256:5a248149c042 -->
# Horizon (daravel_horizon)

`daravel_horizon` menjalankan queue worker di bawah supervisor, seperti
Laravel Horizon. Supervisor adalah pool worker bernama yang mengerjakan
beberapa queue pada satu koneksi queue. Setiap worker adalah isolate dalam
proses yang sama, dengan aplikasinya sendiri. Satu master per proses
menjalankan worker, mengatur ukuran setiap pool menurut beban queue-nya,
menjalankan worker baru saat ada yang keluar, dan membunuh worker yang
job-nya berjalan melewati timeout. Sebuah dashboard menampilkan queue,
worker, serta job yang selesai atau gagal.

`dartisan queue:work` ([Queue](background.md#queue)) adalah satu worker
pada queue yang tetap. Pakai Horizon bila Anda menginginkan beberapa worker
dalam satu proses, pool yang mengikuti beban, job yang memblokir worker-nya
dihentikan, atau dashboard-nya.

## Yang dibutuhkan
<!-- sha256:8e0037411e9e -->

- **Queue yang dibaca setiap isolate**: `QUEUE_CONNECTION=database` (tabel
  `jobs` dari `CreateJobsTable`, yang bisa dipakai bersama aplikasi Laravel)
  atau `QUEUE_CONNECTION=redis` ([daravel_redis](redis.md)). Queue `sync`
  menjalankan job di tempat job itu di-dispatch dan queue `memory` milik
  satu isolate, sehingga worker di isolate lain tidak mendapat apa pun dari
  keduanya.
- **PostgreSQL, MySQL, atau MariaDB di bawah queue database di
  production.** Pada file SQLite, worker yang dibunuh tetap memegang write
  lock sampai proses di-restart. `dartisan horizon` memperingatkannya saat
  start, dan supervisor yang di-embed di server menolak berjalan kecuali
  `HORIZON_ALLOW_SQLITE=true` (untuk development).
- **Store** untuk yang ditampilkan dashboard: `process` (default, tanpa
  persiapan), `database`, atau `redis`. Lihat [Store](#store).

## Instalasi
<!-- sha256:7d0eb041f141 -->

```bash
dart pub add daravel_horizon      # atau: dartisan pub:add horizon
```

`daravel_horizon` hadir bersama 1.28.0: tulis versi yang sama untuk paket
ini, untuk `daravel`, dan untuk setiap paket Daravel lain yang dipakai
aplikasi.

```yaml
dependencies:
  daravel: ^1.28.0
  daravel_horizon: ^1.28.0
  dartisan_cli: ^1.28.0
```

`withHorizon` mendaftarkan supervisor, store, dan dashboard, dan
`horizonCommands` adalah perintah `dartisan`-nya. `dartisan pub:add horizon`
menuliskan keduanya dan menambahkan baris `HORIZON_*` ke `.env.example`.

```dart
// bootstrap/app.dart
import 'package:daravel/daravel.dart';
import 'package:daravel_horizon/daravel_horizon.dart';

Application createApp() => Application.configure(basePath: '.')
    .withMigrations(const [CreateJobsTable()])
    .withHorizon(
      createApp: createApp,
      plans: const [
        SupervisorPlan(
          name: SupervisorName('supervisor-1'),
          queues: [QueueName('high'), QueueName('default')],
          maxProcesses: 8,
        ),
      ],
    )
    .create();
```

```dart
// bootstrap/commands.dart
import 'package:daravel_horizon/commands.dart';
import 'package:dartisan_cli/dartisan_cli.dart';

final List<CommandFactory> commands = [...horizonCommands];
```

`createApp:` menerima factory aplikasi itu sendiri, sebuah fungsi
top-level: setiap worker isolate membangun aplikasinya dengan fungsi itu.
`bin/dartisan.dart` memberikan `commands` ke `DartisanRunner`, seperti di
setiap aplikasi; perintahnya berada di library tersendiri
(`commands.dart`), sehingga server tidak ikut meng-compile CLI. Tanpa
`plans:` ada satu supervisor, `supervisor-1`, dengan satu worker pada queue
`default`.

## Supervisor
<!-- sha256:d8b47bc216f1 -->

Sebuah `SupervisorPlan` menjelaskan satu supervisor:

| Field | Default | Arti |
| :-- | :-- | :-- |
| `name` | wajib | `SupervisorName('web')`. Worker-nya bernama `horizon-web-1`, `horizon-web-2`, ... |
| `connection` | `QUEUE_CONNECTION` | Koneksi queue |
| `queues` | `[QueueName('default')]` | Queue-nya, menurut urutan prioritas |
| `balance` | `BalanceStrategy.auto` | Cara worker dibagi ke queue |
| `autoScalingStrategy` | `AutoScalingStrategy.time` | Dasar `auto` menentukan ukuran pool: `time` atau `size` |
| `minProcesses`, `maxProcesses` | `1`, `1` | Jumlah worker paling sedikit dan paling banyak. `minProcesses: 0` membiarkan pool `auto` yang menganggur tanpa worker |
| `balanceMaxShift` | `1` | Jumlah worker paling banyak yang ditambah atau dikurangi per evaluasi |
| `balanceCooldown` | 3 detik | Jarak waktu antara dua evaluasi pool `auto` |
| `maxJobs`, `maxTime` | tidak ada (`0` juga) | Worker keluar setelah sebanyak itu job atau selama itu, lalu worker baru berjalan |
| `tries`, `backoff`, `timeout` | tidak ada | Menggantikan nilai milik job |
| `sleep` | 3 detik | Jeda worker yang menganggur di antara dua poll |
| `force` | `false` | Worker tetap mengambil job selama mode maintenance ([Mode maintenance](deployment.md#mode-maintenance)) |
| `nice` | `0` | Diterima demi kesetaraan dengan Laravel Horizon; tidak berpengaruh pada isolate |

`plans:` adalah supervisor untuk setiap environment (`defaults` di
`config/horizon.php`). `environments:` berisi plan per `APP_ENV`: plan di
sana menggantikan plan dengan nama yang sama, dan plan dengan nama baru
ditambahkan. `waits:` memberi queue target waktu tunggunya.

```dart
.withHorizon(
  createApp: createApp,
  plans: const [
    SupervisorPlan(
      name: SupervisorName('web'),
      queues: [QueueName('high'), QueueName('default')],
      maxProcesses: 8,
      balanceMaxShift: 2,
    ),
    SupervisorPlan(
      name: SupervisorName('reports'),
      queues: [QueueName('reports')],
      balance: BalanceStrategy.off,
      maxProcesses: 1,
      timeout: Duration(minutes: 5),
    ),
  ],
  environments: const {
    'local': [
      // Takes the place of the whole `web` plan: name every field again.
      SupervisorPlan(
        name: SupervisorName('web'),
        queues: [QueueName('high'), QueueName('default')],
        maxProcesses: 2,
      ),
    ],
  },
  waits: {
    'database:high': 15.seconds,
    'database:default': 60.seconds,
  },
)
```

Key pada `waits` berbentuk `connection:queue`, dan queue tanpa entri punya
target waktu tunggu 60 detik. `Duration.zero` berarti tanpa target: tidak
ada `LongWaitDetected` untuk queue itu, seperti di Laravel. Map yang dipakai tanpa `waits:` hanya
menyebut `database:default`, dan key yang tidak dikerjakan supervisor mana
pun menjadi peringatan konfigurasi: berikan `waits:` bila koneksi queue
bukan `database` atau tidak ada supervisor yang mengerjakan `default`.

### Strategi balance
<!-- sha256:5f3aaf28f9ec -->

| `balance` | Pool | Worker |
| :-- | :-- | :-- |
| `off` | `maxProcesses`, tetap | Masing-masing mem-poll setiap queue menurut urutan prioritas, seperti `queue:work --queue=a,b` |
| `simple` | `maxProcesses`, tetap | Dibagi rata ke queue; sisanya untuk queue pertama |
| `auto` | Mulai dari `minProcesses`, lalu mengikuti beban | Dibagi ke queue menurut kebutuhannya |

### Yang diputuskan auto-scaler
<!-- sha256:eb2dbd78600e -->

Setiap `balanceCooldown`, master mengevaluasi setiap supervisor `auto`
dengan `decide`, fungsi murni dari plan, ukuran pool, dan, per queue:

- `Q`, job yang menunggu, serta waktu tunggu job tertua yang siap
  dijalankan;
- `λ`, job per detik, dan `T`, rata-rata waktu jalannya, diukur dari job
  queue itu yang selesai dalam satu menit terakhir (dari store). Keduanya
  dihaluskan dari satu evaluasi ke evaluasi berikutnya: ukuran baru
  berbobot `HORIZON_EWMA_ALPHA` (0,3) dan nilai sebelumnya berbobot
  sisanya. Sebelum ada waktu jalan yang terukur, `T` adalah satu detik;
- `W`, target waktu tunggu queue itu (`waits`).

Lalu ia memutuskan:

1. **Kebutuhan setiap queue.** `time`: `ceil(Q·T / W + λ·T)` worker, cukup
   untuk menghabiskan backlog dalam target waktu tunggu sambil tetap
   mengimbangi job yang datang. `size`:
   `ceil(Q / HORIZON_JOBS_PER_PROCESS)`. Dengan 120 job menunggu, waktu
   jalan satu detik, tiga job per detik, dan target 60 detik, `time`
   membutuhkan 120·1/60 + 3·1 = 5 worker.
2. **Pool.** Jumlah semua kebutuhan, dijaga di antara `minProcesses` dan
   `maxProcesses`.
3. **Naik.** Pool yang lebih kecil dari itu bertambah pada evaluasi ini,
   paling banyak `balanceMaxShift`.
4. **Turun.** Pool yang lebih besar dari itu berkurang, paling banyak
   `balanceMaxShift`, hanya setelah dua evaluasi berturut-turut dengan job
   tertua setiap queue menunggu kurang dari setengah targetnya. Hitungan
   lalu dimulai lagi, sehingga pool berkurang paling sering setiap dua
   evaluasi. Worker yang menganggur dihentikan lebih dulu; worker yang
   sibuk menyelesaikan job-nya.
5. **Pembagian.** Worker dibagi ke queue sebanding dengan kebutuhannya.
   Queue yang punya job menunggu mendapat sedikitnya satu selama masih ada
   worker, dan sisanya mem-poll setiap queue menurut urutan prioritas.

`balanceCooldown` adalah jarak waktu antar evaluasi; tidak ada cooldown
lain. Evaluasi yang masih berjalan saat evaluasi berikutnya tiba membuat
evaluasi berikutnya itu dilewati.

Bila job tertua sebuah queue sudah menunggu lebih lama dari targetnya,
event aplikasi menerima `LongWaitDetected` (`connection`, `queue`, `wait`,
`threshold`), paling sering sekali per queue setiap lima menit: pasang
listener untuknya ([Event](background.md#event)) agar diberi tahu. Waktu
tunggu dibaca saat supervisor dievaluasi: untuk `off` dan `simple`, sekali,
saat Horizon start.

### Pengaturan
<!-- sha256:9dbce0a2ac1f -->

Pengaturan lainnya berasal dari `.env`:

| Pengaturan | Default | Arti |
| :-- | :-- | :-- |
| `HORIZON_ENABLED` | `true` | `false` tidak menjalankan supervisor dan menjawab 404 di dashboard |
| `HORIZON_NAME` | `horizon` | Nama Horizon ini di signal store dan di `/api/masters` |
| `HORIZON_PATH` | `/horizon` | Tempat dashboard disajikan; `/` diperbolehkan |
| `HORIZON_STORE` | `process` | `process`, `database`, atau `redis`; selain itu error konfigurasi |
| `HORIZON_STORE_CONNECTION` | koneksi default | Koneksi database untuk store `database`, atau koneksi Redis untuk store `redis` |
| `HORIZON_STORE_MAX_PER_STATUS` | `10000` | Jumlah job paling banyak yang didaftar store `redis` per status; di bawah 1 adalah error konfigurasi |
| `HORIZON_KILL_GRACE` | `10` | Detik sebuah job boleh berjalan melewati timeout sebelum worker-nya dibunuh |
| `HORIZON_SHUTDOWN_TIMEOUT` | `30` | Detik `dartisan horizon` menunggu job yang berjalan saat berhenti, sebelum membunuh worker-nya ([Berhenti](#berhenti)); `0` tidak menunggu sama sekali. Di bawah 0 atau bukan bilangan bulat menghentikan boot |
| `HORIZON_HEARTBEAT_MS` | `1000` | Seberapa sering worker melapor ke master. Di bawah 50 adalah error konfigurasi; di bawah 250 peringatan di luar `APP_ENV=testing` |
| `HORIZON_MEMORY_LIMIT` | `0` | Megabyte resident memory proses; bila terlampaui, worker diganti satu per satu, yang menganggur lebih dulu; `0` berarti tanpa batas |
| `HORIZON_QUARANTINE_AFTER` | `2` | Job yang menjatuhkan worker-nya sebanyak ini dipindahkan ke `failed_jobs` |
| `HORIZON_EWMA_ALPHA` | `0.3` | Penghalusan `λ` dan `T`: di atas 0, paling besar 1 |
| `HORIZON_JOBS_PER_PROCESS` | `100` | Job menunggu per worker pada strategi `size` |
| `HORIZON_IDLE_TX_TIMEOUT` | tidak diisi | Detik `DB_IDLE_TRANSACTION_TIMEOUT` yang diberikan ke worker bila environment tidak mengisinya. Tidak diisi: `timeout` plan terpanjang (60 detik untuk plan tanpa `timeout`) ditambah `HORIZON_KILL_GRACE` ditambah tiga heartbeat, 73 detik dengan nilai default. `0`: tidak ada |
| `HORIZON_ALLOW_SQLITE` | `false` | Mengizinkan supervisor yang di-embed berjalan pada queue file SQLite (hanya untuk development) |
| `HORIZON_FAST_TERMINATION` | `false` | Dibaca demi kesetaraan dengan Laravel Horizon; tidak dipakai apa pun |

## Menjalankannya
<!-- sha256:48b79081cac1 -->

```bash
dart run bin/dartisan.dart horizon                       # proses tersendiri
dart run bin/dartisan.dart horizon --dashboard=:8090     # dengan dashboard
dart run bin/dartisan.dart serve --embed-worker=horizon  # di server HTTP
```

`SERVER_EMBED_WORKERS=horizon` meng-embed-nya seperti flag itu
([Operasional](operations.md#embedded-worker-dan-coordinator-service)).
Setiap worker mem-boot aplikasi di isolate-nya sendiri, dengan koneksi
database-nya sendiri: hitung `maxProcesses` setiap supervisor ke dalam
[anggaran koneksi](operations.md#koneksi-database).

### Berhenti
<!-- sha256:c1b8b45d8f60 -->

- **`dartisan horizon`** menghentikan supervisor-nya saat menerima
  `SIGINT`, `SIGTERM` (tidak dipantau di Windows), atau
  `dartisan horizon:terminate`. Setiap worker diminta berhenti: ia
  menyelesaikan job yang sedang dijalankannya lalu keluar. Worker yang
  masih berjalan setelah `HORIZON_SHUTDOWN_TIMEOUT` (default 30 detik)
  dibunuh (alasan `shutdown`), dan job yang dijalankan masing-masing
  langsung tersedia lagi, percobaannya tetap dihitung
  ([di bawah](#worker-yang-dibunuh-dan-yang-crash)). Perintah itu lalu
  mencetak `Horizon stopped.` dan prosesnya berakhir dengan exit code 0.
  Setelah pembunuhan pada queue file SQLite
  ([di bawah](#worker-yang-dibunuh-dan-yang-crash)) perintah itu menunggu
  `HORIZON_KILL_GRACE`, bukan `HORIZON_SHUTDOWN_TIMEOUT`, mencetak alasannya
  berhenti sebagai gantinya, dan berakhir dengan exit code 75, agar
  manajer proses menjalankannya ulang. Di 1.28.0-rc.1 prosesnya tidak
  berakhir setelah pesan mana pun dari keduanya: manajer proses harus
  membunuhnya.
- **Supervisor yang di-embed** berhenti bersama server. Worker-nya mendapat
  tiga perempat shutdown timeout server
  ([Graceful shutdown](operations.md#graceful-shutdown)) untuk selesai;
  `HORIZON_SHUTDOWN_TIMEOUT` tidak berlaku. Worker yang masih berjalan saat
  itu dibunuh (alasan `shutdown`) dan job-nya dikembalikan, seperti di
  atas. `horizon:terminate` menghentikan supervisor dan membiarkan server
  tetap berjalan; supervisor baru berjalan lagi saat server dijalankan
  ulang.
- **`horizon:pause`** membuat setiap worker berhenti mengambil job
  sementara job yang berjalan diselesaikan; `horizon:continue` membuatnya
  mengambil job lagi. Supervisor `auto` mempertahankan jumlah worker-nya
  selama dijeda, dan, kecuali punya `force`, selama aplikasi sedang down.

### Di bawah orchestrator
<!-- sha256:9f34508491fa -->

Kubernetes, systemd, Docker, dan Supervisor mengirim `SIGTERM`, menunggu
masa tenggang, lalu membunuh prosesnya: Kubernetes
`terminationGracePeriodSeconds` (default 30), systemd `TimeoutStopSec`,
`docker stop --timeout` (`-t`, default 10), Supervisor `stopwaitsecs`
(default 10). Atur `HORIZON_SHUTDOWN_TIMEOUT` beberapa detik di bawah masa
tenggang itu, agar Horizon membunuh worker-nya sendiri dan mengembalikan
job-nya sebelum prosesnya dibunuh. Bila keduanya memakai default 30 detik
(Horizon dan Kubernetes), kubelet bisa mengirim `SIGKILL` tepat saat
Horizon mengembalikan job-nya. Job yang justru dibunuh oleh manajer proses tetap
ter-reserve sampai `QUEUE_RETRY_AFTER`.

```yaml
# Kubernetes: 60 detik untuk berhenti, Horizon selesai dalam 50.
spec:
  terminationGracePeriodSeconds: 60
  containers:
    - name: horizon
      args: ["dart", "run", "bin/dartisan.dart", "horizon"]
      env:
        - name: HORIZON_SHUTDOWN_TIMEOUT
          value: "50"
```

Hubungan ketiga angka itu:

- **Timeout job di bawah `HORIZON_SHUTDOWN_TIMEOUT`.** Job yang berjalan
  kurang dari batas itu selesai sebelum worker-nya berhenti. Job yang lebih
  lama bisa terpotong: percobaannya dihitung, dan ia dijalankan lagi hanya
  bila percobaannya masih tersisa (`tries` default-nya 1, jadi job itu
  lalu gagal dengan `MaxAttemptsExceededException` dan menunggu di
  `failed_jobs` untuk `queue:retry`). Beri job seperti itu lebih banyak
  percobaan, atau masa tenggang yang cukup untuk timeout-nya.
- **`QUEUE_RETRY_AFTER` di atas setiap timeout job ditambah
  `HORIZON_KILL_GRACE`**, seperti [di bawah](#timeout-dan-retry_after).
  Itulah lamanya job tetap ter-reserve bila tidak ada yang
  mengembalikannya, misalnya saat proses dibunuh sebelum batas waktu
  Horizon.
- **`HORIZON_SHUTDOWN_TIMEOUT` di bawah masa tenggang.** Di atasnya, manajer
  proses membunuh Horizon lebih dulu, dan job yang dijalankannya baru
  kembali setelah `QUEUE_RETRY_AFTER`.

### Timeout dan `retry_after`
<!-- sha256:34ae62d2a98d -->

Worker yang menjalankan job dinilai dari job itu, bukan dari heartbeat-nya:
handler yang melakukan pekerjaan sinkron memblokir isolate-nya dan tidak
mengirim heartbeat. Master membunuh worker itu setelah job berjalan
melewati timeout-nya (`timeout` plan, kalau tidak ada milik job itu
sendiri) ditambah `HORIZON_KILL_GRACE`, dan paling lambat satu heartbeat
(sedikitnya satu detik) sebelum queue boleh menyerahkan job itu ke worker
lain, yaitu waktu yang ditentukan `QUEUE_RETRY_AFTER`. Percobaannya tetap
dihitung. Job itu lalu langsung tersedia lagi, atau gagal pada reservasi
berikutnya bila percobaannya sudah habis, `retryUntil`-nya sudah lewat,
sudah mencapai `maxExceptions`, atau punya `failOnTimeout`.
[Percobaan, timeout, dan `retry_after`](background.md#percobaan-timeout-dan-retry_after)
memuat aturannya, reservasi yang terus diperpanjang job yang berjalan, dan
batasan yang diketahui.

- `QUEUE_RETRY_AFTER` harus menyisakan sedikitnya satu detik untuk job
  sebelum kill itu. Dengan heartbeat default, boot menolak nilai di bawah 3
  pada queue database dan di bawah 2 pada queue Redis.
- `timeout` plan ditambah `HORIZON_KILL_GRACE` yang melebihi
  `QUEUE_RETRY_AFTER` menjadi peringatan konfigurasi: job yang memblokir
  worker-nya lalu dibunuh oleh `retry_after`, sebelum timeout-nya.

### Worker yang dibunuh dan yang crash
<!-- sha256:1ddf5180019c -->

| Yang terjadi | Worker | Job-nya |
| :-- | :-- | :-- |
| Job berjalan melewati batasnya (alasan `timeout`) | Dibunuh dan diganti | Seperti di atas; tidak pernah dihitung untuk `HORIZON_QUARANTINE_AFTER` |
| Worker tidak selesai mem-boot aplikasinya dalam satu menit (alasan `boot`) | Dibunuh dan diganti setelah jeda di bawah | Ia belum mengambil job |
| Worker yang menganggur tidak mengirim apa pun selama empat heartbeat (alasan `lease`) | Dibunuh dan diganti | Ia belum melaporkan job. Job yang sudah di-reserve tetapi belum dilaporkan kembali setelah `retry_after` |
| Worker jatuh sendiri saat menjalankan job | Diganti | Langsung tersedia lagi. Job yang melakukannya `HORIZON_QUARANTINE_AFTER` kali dipindahkan ke `failed_jobs` dengan `JobQuarantinedException` dan keluar dari queue-nya; `queue:retry` menjalankannya lagi |
| Proses melewati `HORIZON_MEMORY_LIMIT` | Diminta berhenti, dan diganti setelah ia keluar | Diselesaikan |
| Horizon berhenti, dan job masih berjalan saat `HORIZON_SHUTDOWN_TIMEOUT` (atau, bila di-embed, tiga perempat `SHUTDOWN_TIMEOUT`) (alasan `shutdown`) | Dibunuh, tidak diganti | Langsung tersedia lagi, percobaannya tetap dihitung; tidak pernah dihitung untuk `HORIZON_QUARANTINE_AFTER`. Job yang tinggal satu heartbeat dari `retry_after`, yang sudah di-reserve tetapi belum dilaporkan, atau milik worker yang keluarnya tidak terdengar dalam satu detik, kembali setelah `retry_after` |

"Langsung tersedia lagi" hanya berlaku selama job itu masih reservation
yang dipegang worker tersebut. Master mengembalikannya dengan attempt yang
terakhir dilaporkan worker, dan queue memory, database, serta Redis
memeriksanya (`AttemptReclaimableQueueDriver`): job yang sudah lepas dari
worker sesaat sebelum worker itu mati (di-release, atau gagal dengan sisa
tries) dan sejak itu di-reserve worker lain tetap dipegang worker lain itu,
dan master mencatat di log bahwa job itu bukan lagi reservation worker yang
dibunuh. Di Redis, worker juga melaporkan identitas reservation-nya
(`ReservationReclaimableQueueDriver`), jadi hal yang sama berlaku untuk job
yang sejak itu di-retry dan attempt-nya sudah sama banyak lagi. Queue driver
buatan sendiri yang hanya mengimplementasikan
`ReclaimableQueueDriver` di-reclaim berdasarkan id, seperti sebelumnya.
Laravel Horizon tidak mengembalikan job: di sana job milik worker yang
dibunuh menunggu `retry_after`. Job yang worker-nya mati selagi Horizon
berhenti juga menunggunya bila queue atau store perlu waktu lebih lama dari
sisa batas waktu shutdown (paling sedikit dua detik).

Pada supervisor dengan `balance` `off` atau `simple`, pengganti worker
yang dibunuh, jatuh, atau tidak dapat mem-boot aplikasinya berjalan setelah
jeda: sebanyak detik jumlah worker
yang hilang dengan cara itu dari supervisor itu dalam satu menit terakhir,
dan satu menit bila lebih dari lima. Supervisor `auto` tidak menunggu jeda
itu: evaluasi berikutnya menentukan ukuran pool lagi dari worker yang
tersisa: langsung naik sampai `minProcesses`, dan dari situ paling banyak
`balanceMaxShift`.

Isolate yang dibunuh meninggalkan koneksi database-nya terbuka selama
proses hidup. Pada PostgreSQL, MySQL, dan MariaDB master mengakhiri session
itu lewat driver sebelum mengembalikan job, sehingga lock-nya dilepas;
`HORIZON_IDLE_TX_TIMEOUT` adalah cadangan di sisi server, dan satu-satunya
untuk worker yang dibunuh saat boot-nya memblokir isolate: worker itu tidak
pernah memberi tahu master tentang session-nya. SQLite tidak
punya pemanggilan seperti itu, dan karena itulah SQLite hanya untuk
development: setelah sebuah kill pada queue file SQLite, `dartisan horizon`
menghentikan supervisor-nya, karena hanya proses baru yang melepas lock
itu. Di sana worker yang menganggur juga diberi `busy_timeout`-nya ditambah
dua heartbeat sebelum dianggap hilang, bila itu lebih lama dari empat
heartbeat (7 detik dengan nilai default).

## Store
<!-- sha256:a23bd89090a6 -->

`HORIZON_STORE` menentukan tempat Horizon menyimpan yang ditampilkan
dashboard: job yang selesai (nama, queue, tag, waktu jalan, worker, baris
pertama error), hitungannya, tag yang dipantau, dan snapshot metrik. Job
pending dibaca dari queue, payload dan exception job yang gagal dari
`failed_jobs`, dan status master dari signal store milik queue.

| Store | Tempat | Butuh | Menyimpan |
| :-- | :-- | :-- | :-- |
| `process` (default) | Memori proses yang menjalankan Horizon, dipakai bersama oleh isolate-nya | Tidak ada. Dashboard harus disajikan oleh proses itu: `serve --embed-worker=horizon`, atau `horizon --dashboard` | Paling banyak 1.000 job per status; hilang saat proses berakhir |
| `database` | Tabel `horizon_jobs`, `horizon_job_counts`, `horizon_job_tags`, `horizon_monitored_tags`, dan `horizon_snapshots`, pada `HORIZON_STORE_CONNECTION` | `CreateHorizonTables()` di `withMigrations` | Tanpa batas jumlah job |
| `redis` | Key yang diawali `REDIS_PREFIX` dan hash tag `{daravel:horizon}`, pada `HORIZON_STORE_CONNECTION` | `daravel_redis` dan `withRedis()`; tanpa itu boot berhenti | Paling banyak `HORIZON_STORE_MAX_PER_STATUS` job per status; hitungannya disimpan terpisah dan tidak terpotong batas itu |

`CreateHorizonTables` membuat tabelnya di `HORIZON_STORE_CONNECTION` bila
`HORIZON_STORE` bernilai `database`, hanya yang belum ada. Tabel `migrations`
tetap di koneksi default. Di koneksi lain, rollback hanya menghapus tabel yang
kosong. Tabel yang berisi baris dibiarkan, dan log menyebut nama tabel,
koneksinya, dan perintah untuk menghapusnya. Aplikasi yang menjalankan migrasi
ini sebelum memilih koneksi tersebut punya tabelnya di koneksi default dan
migrasinya sudah tercatat, sehingga `migrate` tidak mengerjakan apa pun: log
lalu menyebut koneksi mana yang tidak punya tabel. Jalankan `delete from
migrations where migration = '0001_01_01_000010_create_horizon_tables'` di
koneksi default, lalu `dartisan migrate`. Tabel lama tetap ada sampai Anda
menghapusnya.

Setiap store menyimpan job yang selesai dan yang di-silence selama 60
menit, job yang gagal dan job dari tag yang dipantau selama 7 hari, serta
24 snapshot terakhir per nama job dan per queue. `withHorizon` tidak punya
parameter untuk waktu-waktu ini. Store `database` menyimpan hitungan di balik
snapshot-nya selama dua setengah jam: ambil snapshot sedikitnya setiap jam,
atau ada job yang tidak terhitung.

Store `database` dan `redis` memungkinkan dashboard di proses lain, atau di
mesin lain, membaca yang dicatat worker. Keduanya menampung catatan dan
menulisnya per batch (setiap 250 ms atau 100 job), di luar transaksi job
itu sendiri, dan sekali lagi saat shutdown. Catatan yang tidak bisa ditulis
dibuang dan dihitung di metrik `horizon_store_dropped_total`: pencatatan
tidak pernah menahan job. Store `database` memangkas sampai 100 baris
kedaluwarsa per tabel saat menulis, paling sering sekali per detik, dan
`dartisan horizon:prune` memangkas semuanya; pada file SQLite store ini
cocok untuk development. Setiap key store `redis` kecuali set tag yang
dipantau kedaluwarsa dengan sendirinya.

Snapshot metrik berisi, per nama job dan per queue, job yang selesai sejak
snapshot sebelumnya dan rata-rata waktu jalannya. Dengan
`HORIZON_STORE=database`, sebuah snapshot menghitung job yang sudah ada saat
snapshot sebelumnya diambil: snapshot pertama tidak menghitung apa pun, dan
setiap job tampil satu snapshot kemudian. Horizon yang sedang berjalan
mengambil satu snapshot saat `horizon:snapshot` memintanya:

```dart
// routes/console.dart
void consoleRoutes(Schedule schedule) {
  schedule.command('horizon:snapshot').everyFiveMinutes();
  schedule.command('horizon:prune').daily(); // for the database store
}
```

## Dashboard
<!-- sha256:15f0f8fa56ba -->

`withHorizon` menyajikan dashboard di `HORIZON_PATH`: halamannya di
`/horizon` dan di `/horizon/{tab}` (`dashboard`, `monitoring`, `metrics`,
`workload`, `pending`, `completed`, `silenced`, `failed`), dan JSON API-nya
di bawah `/horizon/api`. `dartisan horizon --dashboard=[host]:port`
menyajikan route ini, dan hanya route ini, dari proses yang menjalankan
Horizon; host-nya `127.0.0.1` bila tidak ditulis. Server itu menerapkan
batas request dan timeout yang dibaca `serve` dari environment
(`HTTP_MAX_HEADERS`, `HTTP_MAX_QUEUE_DELAY`, `HTTP_REQUEST_TIMEOUT` dan yang
lain di [Konfigurasi](configuration.md#variabel-umum)), dan nilai yang
ditolak `serve` menghentikan command sebelum supervisor-nya mulai. Dengan
`HORIZON_ENABLED=false` setiap route menjawab 404.

### Siapa yang boleh membukanya
<!-- sha256:5229068b0372 -->

Setiap request, ke halaman maupun ke API, diotorisasi setelah middleware
route oleh `DashboardGate`, aturan yang dipakai bersama oleh
dashboard-dashboard Daravel:

1. `APP_ENV=local`: terbuka. Environment lain tidak, termasuk `testing`.
2. Selain itu, callback yang diberikan ke `HorizonDashboard.auth` yang
   memutuskan, bila ada.
3. Selain itu, gate `viewHorizon` yang memutuskan, bila didefinisikan.
4. Selain itu, jawabannya 403.

Callback atau gate yang melempar exception menolak request, dan error-nya
dicatat di log. Middleware tidak pernah membuka dashboard: middleware hanya
membawa session dan user-nya. Tanpa `middleware:`, dashboard berada di
belakang group `web` bila aplikasi punya group itu (`withSession()`),
sehingga gate melihat user yang sedang login:

```dart
.withPolicies(
  (gate) => gate.define('viewHorizon', (user, _) => user?.authIdentifier == 1),
)
```

Tanpa session tidak ada user. Putuskan per request, misalnya dari header
rahasia yang ditambahkan proxy:

```dart
HorizonDashboard.auth(
  (request) =>
      constantTimeEquals(request.header('x-horizon-key') ?? '', horizonKey),
);
```

Callback itu disimpan per isolate: pasang di dalam `createApp`, bukan di
`main()`, agar setiap isolate server memilikinya. Entri `middleware:` yang
tidak didaftarkan aplikasi menghentikan boot.

Payload ditampilkan tanpa hidden Context
([Context](background.md#context)) dan dengan nilai key `LOG_REDACT`
diganti, seperti di log.

Halaman ini punya Content-Security-Policy sendiri, dengan nonce baru untuk
style dan script inline-nya. Bila htmx menukarnya ke halaman yang
menautkannya, style-nya, yang ada di head, hilang (htmx 1.x dan 2.x hanya
mengambil body), dan script-nya tidak berjalan di bawah policy halaman itu,
yang tidak mencantumkan nonce tersebut. Karena itu request htmx untuk sebuah tab (`HX-Request: true`,
yang dikirim link ber-`hx-boost`) dijawab `204` dengan `HX-Redirect` ke URL
yang sama, dan htmx memuatnya sebagai halaman utuh alih-alih menukarnya ke
halaman itu.

### JSON API
<!-- sha256:e2136dbb0b18 -->

Route-nya memakai nama Laravel Horizon (`horizon.stats.index`, ...);
`stream` dan `retry-all` adalah tambahan, begitu pula `horizon.view`,
route sebuah tab dashboard. Path berada di bawah
`HORIZON_PATH/api`.

| Method dan path | Jawaban |
| :-- | :-- |
| `GET /stats` | Status, apakah aplikasi sedang `down` (`null` bila maintenance store-nya tidak menjawab dalam satu detik), job per menit, job satu jam terakhir, job gagal satu minggu terakhir, worker, perkiraan waktu tunggu per queue |
| `GET /workload` | Setiap queue dari setiap supervisor: job menunggu, worker, perkiraan waktu tunggu dalam detik |
| `GET /masters` | State master dan worker setiap supervisor |
| `GET /stream` | Server-sent events: `stats` dan `workload` setiap detik |
| `GET /monitoring`, `POST /monitoring` (`tag`), `GET` dan `DELETE /monitoring/{tag}` | Tag yang dipantau; mulai memantau satu tag; job-nya; berhenti memantaunya |
| `GET /metrics/jobs`, `/metrics/jobs/{name}`, `/metrics/queues`, `/metrics/queues/{queue}` | Nama yang punya snapshot, dan snapshot milik satu nama |
| `GET /jobs/pending`, `/jobs/completed`, `/jobs/silenced`, `/jobs/failed` | Daftar, dengan paging `limit` (50, paling banyak 500) dan `starting_at` |
| `GET /jobs/{uuid}`, `GET /jobs/failed/{uuid}` | Satu job yang tercatat; job gagal beserta payload dan exception-nya |
| `POST /jobs/retry/{uuid}` | Mem-push job gagal kembali ke queue-nya. 409 selama job itu masih ada di sana (Redis): worker-nya belum menghapusnya |
| `POST /jobs/retry-all` | Mem-push kembali paling banyak 1.000 job gagal, atau sebanyak yang sempat dalam 10 detik, per request. Jawabannya menyebut berapa yang `remaining`; panggil lagi dengan `after` dan `up_to` yang diberikannya. 409 selama ada yang lain berjalan |

## Perintah
<!-- sha256:1d9cded7e17a -->

| Perintah | Fungsi |
| :-- | :-- |
| `horizon [--dashboard=[host]:port]` | Menjalankan supervisor di proses ini |
| `horizon:status` | Mencetak apakah Horizon `running`, `paused`, atau `inactive`, dan apakah worker-nya menunggu karena aplikasi sedang down, atau bahwa hal itu tidak diketahui; exit code 1 bila inactive |
| `horizon:list` | Worker: nama, supervisor, queue, job yang diproses, sibuk; lalu percobaan terakhir yang dibunuh karena melewati timeout |
| `horizon:supervisors` | Setiap supervisor: queue, worker dari `minProcesses..maxProcesses`, balance, dan apakah ia `running`, `paused`, atau `inactive` |
| `horizon:pause`, `horizon:continue` | Setiap worker berhenti mengambil job; mengambilnya lagi |
| `horizon:pause-supervisor <name>`, `horizon:continue-supervisor <name>` | Hal yang sama untuk satu supervisor |
| `horizon:terminate [--wait]` | Worker menyelesaikan job-nya dan Horizon berhenti; `--wait` menunggu sampai inactive, paling lama 10 menit. Perintah ini gagal bila sampai saat itu Horizon tidak menyatakan sudah berhenti, juga bila Horizon tidak lagi menulis statusnya: apakah worker-nya sudah selesai tidak diketahui |
| `horizon:clear [--queue=default] [--connection=] [--force]` | Menghapus setiap job sebuah queue; di production hanya dengan `--force` |
| `horizon:forget <id>`, `horizon:forget --all` | Menghapus satu job gagal, menurut id atau uuid, atau semuanya |
| `horizon:snapshot` | Meminta Horizon yang berjalan mengambil snapshot metrik |
| `horizon:prune` | Menghapus baris store `database` yang melewati masa simpannya; store lain memangkas dirinya sendiri |

Perintah yang berbicara dengan Horizon yang sedang berjalan (semua kecuali
`horizon`, `clear`, `forget`, dan `prune`) melewati signal store milik
queue (`QUEUE_SIGNAL_STORE`, lihat [Queue](background.md#queue)): dengan
queue database itu adalah store `file`, yang menjangkau satu mesin. Master
membaca perintah setiap detik dan menulis statusnya setiap lima detik;
master yang diam selama 15 detik terbaca `inactive`.

## Perbedaan dari Laravel Horizon
<!-- sha256:d63a0ea0006d -->

- **Worker adalah isolate dalam satu proses**, bukan proses. `nice` tidak
  berpengaruh, `HORIZON_MEMORY_LIMIT` mengukur seluruh proses (isolate
  berbagi heap), dan plan tidak punya `memory` sendiri.
- **Redis opsional.** Horizon mengerjakan queue database maupun queue
  Redis, dan menyimpan datanya di store `process` kecuali `HORIZON_STORE`
  berisi `database` atau `redis`. Dengan store `process`, dashboard yang
  disajikan proses lain dari proses yang menjalankan Horizon tidak
  menampilkan apa pun.
- **`plans:` berjalan di setiap environment**, juga di environment yang
  tidak tercantum di `environments:`, dan plan di `environments:`
  menggantikan seluruh plan dengan nama itu. Laravel Horizon menggabungkan
  setiap supervisor sebuah environment di atas `defaults` opsi demi opsi
  (supervisor yang hanya disebut di `defaults` berjalan di setiap
  environment yang dicantumkannya) dan tidak menjalankan apa pun di
  environment yang tidak dicantumkannya.
- **Tidak ada `config/horizon.php`.** Plan ditulis dalam Dart, sisanya
  `HORIZON_*`. `HorizonConfig` punya `trim`, `silenced`, dan
  `silencedTags`, tetapi tidak ada pengaturan maupun parameter
  `withHorizon` yang mengisinya: tidak ada job yang di-silence dan masa
  simpannya adalah yang disebut di atas.
- **Pool hanya berkurang setelah dua evaluasi tenang berturut-turut.**
- **Opsi plan.** `autoScalingStrategy` bernilai `time` atau `size`; `log`
  dan opsi `rest` milik Laravel Horizon tidak ada.
- **Tanpa notifikasi.** `LongWaitDetected` di-dispatch ke event aplikasi
  dan tidak ada lagi yang dikirim.
- **Job yang dibunuh karena melewati timeout** dicatat gagal pada reservasi
  berikutnya, bukan pada saat timeout.
- **Berhenti punya batas waktu sendiri.** Master Laravel Horizon menunggu
  supervisor-nya selama `timeout` supervisor yang terpanjang, dan setiap
  supervisor menunggu worker-nya tanpa batas kecuali `fast_termination`
  aktif. `dartisan horizon` menunggu `HORIZON_SHUTDOWN_TIMEOUT`, lalu
  membunuh worker yang masih berjalan dan langsung mengembalikan job-nya.
  `HORIZON_FAST_TERMINATION` dibaca dan tidak berpengaruh apa-apa.
- **Tag tidak dibaca dari model milik job**: job menyebutkannya di `tags`.
  `HorizonTags.model(user)` menulis `User:42` untuk model atau `ModelRef`.
- **Dashboard** tidak punya batch, menambahkan `retry-all` dan `stream`,
  dan tidak pernah mengembalikan hidden Context dari payload.
- **Perintah.** `horizon:install`, `horizon:purge`, `horizon:listen`, dan
  `horizon:clear-metrics` tidak ada; `horizon:prune` adalah tambahan.
