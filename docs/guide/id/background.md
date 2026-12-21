<!-- source: background.md sha256:679c31cfc9e7 -->
# Cache, event, queue, dan penjadwalan

<!-- include: packages/daravel/test/docs/guide_examples_test.dart#cache-events-queue -->
```dart
final total = await Cache.remember(
  'posts.count',
  5.minutes,
  () => Post.query().count(),
);

await Event.dispatch(const PostPublished(1));
await Queue.dispatch(const PublishPost(1)).onQueue('posts');
```
<!-- /include -->

## Cache

Store: `process` (bawaan: dibagi semua isolate server melalui
coordinator), `memory` (per isolate, LRU), `file`, dan `database` (tabel
`cache` dari Laravel).
`Cache.remember`, `flexible` (stale-while-revalidate), `increment`, `pull`,
dan `lock` (atomic lock, gagal tertutup) mengikuti Laravel.
Lock pada store `file` berlaku antar-proses yang berbagi direktorinya
(berkas lock) dan antar-isolate di setiap proses (coordinator), diambil dan
dilepas di keduanya sekaligus; biayanya beberapa milidetik per acquire dan
release (sekitar 2,5 ms di Linux, 5,5 ms di Windows). `increment` pada store
`database` hanya menghitung bilangan bulat (digit, atau bilangan bulat yang
tersimpan sebagai angka) dan selebihnya tidak menyentuh nilai lalu melempar
galat, sedangkan Laravel menjawab `false`; store `memory` dan `file`
menghitung nilai lain sebagai 0, seperti store array dan file Laravel.
Kolom `key` dan `owner` lock pada store `database` menampung 255 karakter:
`acquireLock`, `add`, dan `increment` menolak kunci yang lebih panjang
dengan `ArgumentError`, penulisan lain gagal dengan `QueryException`. Nilai
cache tidak dibagi antara Laravel dan Daravel (masing-masing punya
serialisasi sendiri): beri masing-masing `CACHE_PREFIX` sendiri pada tabel
bersama.
Di store `process`, lock yang diberikan coordinator setelah jawabannya
timeout langsung dilepas alih-alih tertahan sampai TTL-nya habis, dan
`lock.block` menganggap percobaan itu tidak berhasil lalu mencoba lagi.
Di bawah `CancellationToken` yang dibatalkan (misalnya job antrean yang
melewati `timeout`-nya), `lock.block` berhenti menunggu dalam sekitar 10 ms
dengan `OperationCancelledException`, bukan pada timeout-nya sendiri, dan
tidak mengambil lock: lock yang didapat saat token dibatalkan dilepas lagi.
Callback yang sudah dijalankan lock dibiarkan selesai.
`Cache.tags(['people', 'artists']).put(...)` memberi tag pada entri dan
`Cache.tags(['people']).flush()` melupakannya, di store `memory` dan
`process` serta dengan [Redis](redis.md#cache-tags), dengan key yang sama
seperti Laravel; `file` dan `database` tidak bisa memberi tag, seperti di
Laravel.

Setiap aplikasi punya coordinator, jadi `process` berjalan di mana saja:
di server dengan beberapa isolate, coordinator itu milik supervisor dan
dibagi isolate-isolatenya; di server dengan satu isolate, command konsol,
test, atau proses `queue:work`, coordinator itu milik aplikasi sendiri dan
hidup selama proses itu; worker Horizon berbagi coordinator prosesnya.
Dibanding `memory`, yang berubah:

- Nilai berbentuk JSON berpindah ke coordinator sebagai JSON, sehingga
  setiap pembacaan mendapat objek baru, tidak pernah objek yang disimpan:
  mengubah list yang Anda baca tidak mengubah yang ada di cache. Berbentuk
  JSON adalah allowlist: string, boolean, null, integer, double yang
  hingga, serta map dan list dari kelas yang persis dibangun `jsonDecode`
  dan literal `<String, dynamic>{}`, `<String, Object?>{}`, `<dynamic>[]`,
  dan `<Object?>[]` (`ProcessStore.isJsonShaped`). `List<dynamic>` yang
  panjangnya tetap atau tidak bisa diubah juga termasuk (VM melaporkannya
  sebagai tipe itu), dan dibaca kembali sebagai list yang bisa tumbuh.
- Nilai lain mempertahankan tipe dan maknanya: koleksi bertipe
  (`Map<String, int>`, `List<String>`, hasil literal map berisi int), map
  konstan, map yang membandingkan key berdasarkan identitas atau dengan
  caranya sendiri, pembungkus cast atau `Delegating*`, NaN, `DateTime`,
  atau objek milik Anda berpindah sebagai objek itu sendiri, disalin
  antar-isolate, sehingga `Cache.get<Map<String, int>>` dan
  `Cache.remember` menemukannya lagi. Bila coordinator milik aplikasi
  sendiri (satu isolate, command, test), atau dari salinan dekat
  `CACHE_PROCESS_L1_TTL`, pembacaan memberi objek yang disimpan, seperti
  pada `memory`: jangan mengubahnya setelah di-cache. Dengan beberapa
  isolate setiap pembacaan adalah salinan, juga di isolate yang
  menyimpannya. Nilai yang tidak bisa dikirim antar-isolate (closure,
  socket) gagal bila ada beberapa isolate, saat itu juga, dengan error
  dari pengirimannya.
- Penyimpanan ini menyimpan `CACHE_PROCESS_MAX_ENTRIES` (10 000) nilai
  untuk seluruh server; yang paling lama tidak dipakai dibuang lebih dulu.

Lock, tag, `increment`, `remember`, `flexible`, denylist JWT, dan sesi
driver `cache` berjalan di atasnya sama seperti di `memory`; sesi membaca
melewati salinan dekat `CACHE_PROCESS_L1_TTL`, sehingga logout di satu
isolate langsung terlihat di isolate lain.
`CACHE_STORE=memory` menyimpan nilai setiap isolate di isolate itu, seperti
bawaan sebelum 1.30; `APP_ISOLATES=auto` lalu menahan server pada satu
isolate ([Operasional](operations.md#app_isolatesauto)).

`Cache.flexible` menyajikan nilai stale sementara satu refresh di latar
belakang per key berjalan. Jika refresh itu gagal, error-nya dicatat di log
(pemanggil sudah mendapat nilainya) dan key tersebut tidak di-refresh lagi
selama 5 detik, sehingga loader yang gagal tidak dijalankan di setiap
request; setelah jendela stale berakhir, nilainya dihitung inline dan
error-nya sampai ke pemanggil. `Cache.remember` membiarkan satu pemanggil
menghitung nilai yang hilang: miss yang bersamaan dalam satu isolate
berbagi perhitungan itu, dan pemanggil di tempat lain mengecek nilainya
(awalnya setiap 10 ms, hingga setiap 100 ms) sampai nilai itu tersimpan
atau batas waktu lock habis.

Setiap store menghitung pembacaan yang menemukan nilai atau tidak, key
yang ditulis, dan key yang dilupakan (`cache_operations_total{store,result}`
di [`/metrics`](operations.md#yang-dipantau), `hit`, `miss`, `write`, dan
`forget`); sebuah hit hanya berharga satu penambahan dan tidak
mengalokasikan apa pun lagi. Pembacaan juga mengirim `CacheHit` Laravel
(dengan nilainya) atau `CacheMissed`, dengan nama store, key seperti yang
Anda berikan, dan tag-nya, selama salah satunya, atau `CacheEvent`,
didengarkan (`Event.listen<CacheHit>(...)`, stream, atau `Event.fake()`);
pembacaan yang tidak didengarkan siapa pun tidak mengirim apa-apa.
`KeyWritten` dan `KeyForgotten` Laravel tidak dikirim. Pembacaan ulang
`Cache.remember` di bawah lock-nya tidak dihitung.

`lock.refresh()` membuat pemilik sebuah lock bisa memperpanjangnya
sepanjang `ttl`-nya lagi terhitung dari sekarang (`refresh(ttl)` untuk
durasi lain), sehingga pekerjaan tanpa batas atas yang pasti bisa memegang
lock pendek dan memperbaruinya selama berjalan, alih-alih mengambil lock
panjang yang tetap tertahan setelah crash:

```dart
final lock = Cache.lock('import:${file.id}', ttl: const Duration(seconds: 15));
if (!await lock.acquire()) {
  return;
}
try {
  for (final chunk in chunks) {
    await importChunk(chunk);
    if (!await lock.refresh()) {
      // Sudah kedaluwarsa atau diambil worker lain: berhenti.
      return;
    }
  }
} finally {
  await lock.release();
}
```

Pengecekan pemilik dan akhir yang baru adalah satu langkah di setiap store
(Redis: sebuah script di samping release; `database`: satu `UPDATE` pada
baris milik owner ini yang belum kedaluwarsa; `process`: di coordinator;
`file`: di bawah mutex berkas lock, untuk kedua lapisannya), sehingga
`refresh` menjawab `false`, dan tidak memperpanjang apa pun, ketika lock
sudah kedaluwarsa, sudah dilepas, atau dipegang owner lain. Akhir yang
baru ditetapkan, bukan ditambahkan: durasi yang lebih pendek mengakhiri
lock lebih cepat. Durasi nol atau kurang menghasilkan `ArgumentError` dan
membiarkan lock seperti semula, karena refresh tidak pernah membebaskan
lock (itu tugas `release`); `acquire` dengan `ttl` seperti itu tidak
ditolak, tetapi mengambil lock yang langsung bebas (1 ms di Redis). Lock
Laravel tidak punya pemanggilan seperti ini. Store
dari package lain mendapatkannya dengan mengimplementasikan
`LockRefreshingCacheStore`; tanpanya, `refresh` melempar
`UnsupportedError`.

`Cache.flush()` dan `dartisan cache:clear` menghapus nilai tetapi
mempertahankan lock, seperti store array dan database di Laravel, sehingga
clear di production tidak menyerahkan lock yang sedang dipegang kepada
pemegang kedua; `Cache.flushLocks()` dan `cache:clear --locks` melepasnya.
Store `database` dan `file` menghapus entri yang kedaluwarsa saat entri itu
dibaca; key yang ditulis sekali dan jarang dibaca lagi (jendela rate limit,
id token yang dicabut) dihapus oleh `dartisan cache:prune-expired [store]`
(jadwalkan setiap jam), oleh lotre pada 2 dari 100 penulisan database
(seperti Laravel membersihkan `cache_locks`), dan oleh proses latar belakang
file store paling sering sekali per jam.

## Event

`Event.listen<OrderShipped>((event) async {...})` atau kelas listener di
`bootstrap/listeners.dart`. `Event.dispatchAfterCommit` menunggu transaksi
yang sedang berjalan. Listener yang di-queue berjalan melalui queue.

## Queue

<!-- include: packages/daravel/test/docs/guide_examples_test.dart#job -->
```dart
final class PublishPost extends Job {
  const PublishPost(this.postId);

  final int postId;

  @override
  String get jobName => 'publish-post';

  @override
  Map<String, Object?> toJson() => {'post_id': postId};

  @override
  Future<void> handle(JobContext ctx) async {
    final post = await Post.findOrFail(postId);
    await post.update({'published': true});
  }
}
```
<!-- /include -->

Job didaftarkan berdasarkan nama di `bootstrap/jobs.dart`
(`JobDefinition('publish-post', (json) => PublishPost(...))`), karena
Daravel tidak memakai reflection. Driver: `sync`, `database` (tabel `jobs` /
`failed_jobs` dari Laravel), dan `memory`. Retry, backoff, timeout, unique
job, job middleware, `queue:work`, `queue:failed`, `queue:retry`, dan
`queue:restart` didukung. Dispatch di dalam transaksi secara default ditunda
sampai commit. Driver `sync` menjalankan job di dalam dispatch-nya, di
isolate yang men-dispatch: loop yang men-dispatch lewat driver ini tanpa I/O
nyata (me-retry job yang langsung gagal lagi pada store di memori) dapat
membuat isolate sibuk dengan microtask, sehingga timer di sekitar loop itu
(`timeout`, batas waktu) baru menyala setelah loop selesai.

### Percobaan, timeout, dan `retry_after`

- Queue database menjalankan setiap job paling sedikit sekali, seperti di
  Laravel, bukan tepat sekali: worker yang kehilangan koneksi setelah job
  berjalan, atau yang dibunuh, membuat job berjalan lagi setelah
  `retry_after`. Galat sementara pada penghapusan setelah job berjalan
  (deadlock, SQLite busy atau locked) diulang selama setengah `retry_after`,
  sehingga tidak lagi membuat job berjalan dua kali, tetapi job tetap harus
  idempoten: buat jalan kedua tidak berbahaya (periksa apakah pekerjaannya
  sudah selesai, kunci idempotensi di kolom unik) atau batasi satu dispatch
  pada satu waktu (`ShouldBeUnique`). SQLite dengan beberapa worker membuat
  galat busy, dan karena itu pengulangan ini, lebih mungkin terjadi.
- Job yang gagal untuk selamanya ditulis ke `failed_jobs` lebih dulu, lalu
  dihapus dari antreannya, dalam satu transaksi bila antrean dan
  `failed_jobs` adalah tabel pada koneksi yang sama; Laravel menghapusnya
  lebih dulu. Bila penulisan itu gagal (tabelnya tidak ada, database
  menolak), job tetap di antreannya dan berjalan lagi setelah `retry_after`,
  dan worker mencatat galatnya di level `error` (paling banyak satu entri
  per menit, dengan jumlah yang terlewat), jadi pasang alert pada entri itu.
- `tries` menghitung setiap reservasi, termasuk release oleh middleware
  (`WithoutOverlapping`, `RateLimitedJob`) atau `ctx.release()`. Job yang
  direservasi lagi setelah percobaan terakhirnya gagal dengan
  `MaxAttemptsExceededException` tanpa dijalankan, seperti di Laravel, begitu
  pula job yang direservasi setelah `retryUntil`-nya lewat; job yang
  di-release sampai sebuah lock bebas membutuhkan `tries` (atau `retryUntil`)
  yang mencakup waktu tunggu itu. `int? get maxExceptions` menggagalkan job
  setelah exception sebanyak itu, berapa pun sisa percobaannya. Di antrean
  database, `tries: 0` (tanpa batas) berakhir pada 255 percobaan, nilai
  terbesar yang dapat ditampung kolom `attempts` Laravel (`TINYINT
  UNSIGNED`): job yang direservasi sesering itu gagal dengan
  `MaxAttemptsExceededException` tanpa dijalankan, dan job di belakangnya
  tetap berjalan (increment Laravel gagal di titik itu pada MySQL).
- `timeout` bersifat kooperatif: ia menandai job dan membatalkan apa pun
  yang memeriksa `ctx.cancelled` atau token pembatalan, tetapi tidak
  menghentikan kerja sinkron yang berat CPU.
- Kode yang menunggu bisa berhenti begitu token dibatalkan, tanpa menunggu
  timeout-nya sendiri. `token.whenCancelled` adalah future yang selesai
  saat `cancel()` dipanggil, atau langsung bila token sudah dibatalkan.
  `token.onCancel(callback)` memanggil callback sekali, di zone tempat ia
  ditambahkan, dan mengembalikan listener yang bisa di-`remove()` bila
  penantiannya selesai lebih dulu. Pakai ini untuk penantian yang berulang
  sepanjang umur token, karena token menyimpan apa pun yang menunggu
  `whenCancelled` sampai token dibatalkan.
- Dart tidak bisa menghentikan future yang sedang berjalan, sehingga handler
  yang melewati `timeout`-nya tetap berjalan. `ctx.cancelled`-nya di-set, dan
  handler itu berjalan dengan `ctx.cancellation` sebagai
  `CancellationToken.current`: `DB.transaction` yang masih dijalankannya
  di-rollback dengan `OperationCancelledException` alih-alih di-commit, dan
  `WithoutOverlapping` menahan lock-nya sampai `expiresAfter`. Worker yang
  job-nya timeout lalu di-release berhenti dengan exit code 1 (`queue:work`
  mengakhiri prosesnya), sehingga process manager menjalankan worker baru.
- Handler yang mengerjakan kerja sinkron panjang (membuat PDF, meng-encode
  JSON besar) memblok isolate-nya: timeout-nya sendiri tidak bisa terpicu
  sampai handler selesai. Di `daravel_horizon`, master menilai worker yang
  sedang menjalankan job berdasarkan timeout job itu (`timeout` plan bila
  di-set, selain itu milik job), bukan berdasarkan heartbeat-nya. Master
  membunuh worker itu setelah job berjalan melewati timeout tersebut ditambah
  `HORIZON_KILL_GRACE` (10 detik), dan paling lambat satu heartbeat (minimal
  satu detik) sebelum queue boleh memberikan job itu ke worker lain:
  `QUEUE_RETRY_AFTER` setelah reservasi di Redis, dan sampai satu detik lebih
  awal di queue database, yang menyimpan reservasi dalam detik bulat (2
  sampai 3 detik untuk `retry_after` 3 detik). Driver menyatakan saatnya
  (`QueuedJob.reservedUntil`), dan master memasang timer untuk tiap job.
  Boot menolak `QUEUE_RETRY_AFTER` yang menyisakan kurang dari satu detik
  untuk menjalankan job. Master dan worker-nya harus memakai
  `QUEUE_RETRY_AFTER` yang sama; bila tidak, master membunuh menurut yang
  lebih awal (sampai satu detik lebih cepat) dan memberi peringatan sekali
  per supervisor.
  Worker memperpanjang reservasi job yang masih berjalan (menunggu, tidak
  terblok) dan memberi tahu master, yang ikut menggeser batasnya: di Horizon
  setiap setengah dari waktu yang disisakan master untuk job itu, jadi dengan
  `QUEUE_RETRY_AFTER` 3 detik di queue database setiap 0,5 detik, dua
  penulisan per detik per job yang berjalan (44 detik untuk bawaan 90
  detik). Perpanjangan yang tidak sampai ke master tepat waktu hanya membuat
  master membunuh lebih awal, tidak pernah menjalankan job dua kali.
  - Percobaan yang dibunuh dihitung satu kali. Master lalu memutuskan, hanya
    dari pengaturan retry job (tidak pernah datanya), hal yang sama dengan
    timeout handler Laravel: job gagal bila percobaannya habis atau
    `retryUntil` sudah lewat, bila timeout ini adalah exception terakhir
    yang diizinkan (`maxExceptions`), atau bila job memakai `failOnTimeout`.
    Selain itu job langsung tersedia lagi (tanpa backoff).
  - Job yang gagal ditandai lebih dulu, dan worker yang mereservasinya
    berikutnya menggagalkannya tanpa menjalankannya, dengan
    `TimeoutExceededException` ("NAME has timed out."): baris `failed_jobs`,
    hook `failed()` dan listener `JobFailed` berjalan di aplikasi worker itu.
    Master tidak menjalankan kode job sama sekali, karena job yang memblok
    isolate-nya bisa memblok isolate master dengan cara yang sama. Berbeda
    dengan Laravel, kegagalan itu dicatat saat reservasi berikutnya, bukan
    pada detik timeout; di antara keduanya job tampak tersedia.
  - Job yang dibunuh sedekat itu dengan `QUEUE_RETRY_AFTER` justru dibiarkan
    sampai `QUEUE_RETRY_AFTER`, sehingga master tidak pernah melepas reservasi
    yang mungkin sudah dipegang worker lain. Dalam hal itu tidak ada tanda:
    job yang percobaannya sudah habis gagal pada pop berikutnya dengan
    `MaxAttemptsExceededException` ("may have previously timed out"), dan job
    `failOnTimeout` yang percobaannya masih tersisa berjalan lagi. Hal yang
    sama berlaku bila queue tidak punya signal store (`QUEUE_SIGNAL_STORE`).
  - Percobaan yang dibunuh tidak memancarkan `JobExceptionOccurred`.
    `horizon:list` dan event `JobTimedOut` menampilkan setiap percobaan
    seperti itu beserta nasibnya: "will fail on next reservation", "made
    available again" atau "left to retry_after".
  - `dartisan horizon:list` menampilkan worker seperti itu sebagai busy dan
    "not reporting for N s", serta mendaftar percobaan yang dibunuh karena
    melewati timeout.
  - Hanya worker idle yang berhenti menjawab yang dibunuh setelah tiga
    heartbeat (lease-nya). Worker melaporkan job begitu driver
    mereservasinya, sebelum `fromJson`: worker yang terblok di `fromJson`
    sudah dikenal menjalankan job itu, dinilai dengan timeout job, dan
    job-nya langsung tersedia lagi. Yang tersisa hanya celah di dalam I/O
    driver sebelum pop kembali, tanpa kode aplikasi di sana.
  - `HORIZON_HEARTBEAT_MS` di bawah beberapa ratus milidetik membuat worker
    sehat dibunuh pada host yang sibuk (lease-nya hanya empat heartbeat);
    `dartisan doctor` dan boot memberi peringatan di bawah 250 ms di luar
    `APP_ENV=testing`.
  - Batas di master dihitung dari saat job *direservasi*, sama dengan
    `retry_after` driver; margin hanya cadangan untuk master yang terlambat
    memutuskan dan untuk pembunuhan itu sendiri (sekitar 0,1 ms). Timeout
    processor dihitung dari awal `handle`, jadi batas master lebih awal
    sebesar `fromJson` dan middleware; `HORIZON_KILL_GRACE` menutup selisih normal.
  - Kerja sinkron yang tidak boleh membuat worker diam sebaiknya dijalankan di
    isolate tersendiri (`Concurrency.run`).
  - Batas yang diketahui: worker di proses atau host lain (server lain,
    worker Laravel pada tabel yang sama) yang jamnya δ lebih cepat bisa
    mengambil job δ lebih awal; margin hanya menutupnya selama δ lebih kecil
    dari margin dikurangi keterlambatan master. Proses yang ditangguhkan
    melewati akhir reservasi (laptop tidur, VM dijeda) dilanjutkan dengan
    pembunuhan dan `pop` worker lain yang berlomba. Engine stream Redis menghitung reservasi
    dengan jam server Redis, jadi jam server yang berjalan cepat atau
    melompat maju memperpendeknya.
- Error asinkron yang dibiarkan tidak tertangkap oleh handler (future yang
  tidak di-await) menggagalkan percobaan setelah handler selesai, tidak
  pernah selagi handler masih berjalan.
- Queue database dan Redis menyerahkan job yang direservasi ke worker lain
  setelah `QUEUE_RETRY_AFTER` (90 detik). Selama job berjalan, worker
  memperpanjang reservasinya setiap setengah `retry_after`, sehingga job yang
  lama tidak dijalankan dua kali sekaligus; job dari worker yang berhenti
  merespons menunggu `retry_after`. Seperti di Laravel, jaga
  `QUEUE_RETRY_AFTER` di atas `timeout` job yang paling lama: worker
  memperingatkan bila timeout sebuah job (atau `--timeout`) tidak di
  bawahnya. Di Redis dan antrean database, worker yang tetap kehilangan
  reservasinya (handler yang memblokir isolate-nya melewati `retry_after`,
  sehingga perpanjangan tidak sempat berjalan) tidak lagi menghapus atau
  me-release job yang sudah diambil worker lain: pemanggilannya tidak
  berbuat apa-apa, dan worker mencatat satu peringatan per job ("ran past
  retry_after"). Naikkan `retry_after` di atas job terlama bila Anda
  melihatnya. Antrean database Laravel hanya memeriksa bahwa barisnya ada.
- Antrean database melewati job yang di-push aplikasi Laravel ke antrean
  yang sama dengan sebuah kursor, dan menemukan job di bawah kursor yang
  jatuh tempo, di-release, atau di-reclaim belakangan lewat
  `available_at`-nya: jaga jam para worker dalam selisih beberapa detik
  (kelonggaran 5 dtk), atau job seperti itu bisa menunggu sampai
  `retry_after`. Kursor
  membutuhkan id integer dari tabel `jobs` Laravel.
- `Queue.dispatch(job)` mem-push job meskipun tidak ada yang meng-await-nya
  (dalam microtask, setelah setter yang dirangkai padanya), seperti Laravel
  mem-push `PendingDispatch` saat keluar dari scope. Meng-await-nya memberi
  id job atau error dari push; push yang gagal dan tidak di-await dicatat ke
  log.

Worker yang menganggur menunggu paling lama `--sleep` (3 detik, seperti
Laravel) di antara polling yang kosong, tetapi push langsung
membangunkannya: di PostgreSQL queue database mengirim `NOTIFY` yang
didengar semua worker di semua mesin, dan queue memory membangunkan worker
di isolate-nya. Worker MySQL dan MariaDB melakukan polling seperti worker
Laravel.

`queue:work`, `queue:restart`, dan server adalah proses yang terpisah,
sehingga apa yang mereka bagi disimpan di luar ketiganya. Dengan queue
database, lock unique job disimpan di cache store `database` (tabel
`cache_locks` dari Laravel), dan sinyal `queue:restart` / `queue:pause` di
store `file`, yang menjangkau semua worker di mesin yang sama;
`QUEUE_SIGNAL_STORE=database` menjangkau worker di semua mesin.

Bila pembukuan worker sendiri gagal, job tidak hilang dan worker tidak
berhenti:

- Listener `JobProcessing`, `JobProcessed`, `JobExceptionOccurred`, atau
  `JobFailed` yang melempar exception dicatat ke log; job tetap dihapus,
  di-release, atau dicatat sebagai gagal, dan unique lock-nya dilepas.
- Bila database atau cache gagal (worker yang dijalankan saat outage, signal
  store di disk yang penuh), worker mencatat error pertama beserta stack
  trace-nya lalu paling banyak satu per menit, menunggu lebih lama di antara
  polling (`--sleep`, dua kali lipat setelah setiap error berikutnya, paling
  lama satu menit, dengan jitter), dan melanjutkan begitu keduanya pulih.
  Flag `queue:pause` yang tidak bisa dibaca dianggap tidak di-pause. Di
  PostgreSQL, `LISTEN` yang tidak bisa dibuka, atau yang terputus, dibuka
  lagi 30 detik kemudian (`DatabaseQueue(listenRetry:)`); sementara itu
  worker melakukan polling.
- Push yang gagal melepas unique lock yang diambilnya dan mengembalikan
  pemilik debounce yang digantikannya, sehingga dispatch berikutnya dari
  unique job tidak dilewati dan dispatch debounced yang sudah ada di queue
  tetap berjalan.
- Di queue Redis, seperti di queue database, job yang payload-nya tidak bisa
  di-decode dihapus dan dicatat di `failed_jobs`.
- `serve` menolak `QUEUE_UNIQUE_LOCK_STORE=memory` dengan beberapa isolate
  atau dengan queue worker embedded: setiap isolate akan menyimpan lock-nya
  sendiri.
- `queue:work --memory=128` menghentikan worker dengan exit code 12 begitu
  prosesnya memakai sebanyak itu megabyte, seperti `--memory` di Laravel
  (tanpa batas secara default).

Untuk monitoring dan operasional (hook yang menjadi dasar dashboard ala
Horizon):

- `List<String> get tags` pada job (misalnya `['user:42']`) disimpan di key
  `tags` pada payload.
- `Queue.connection().oldestWait('emails')` memberi tahu berapa lama job
  siap yang paling tua sudah menunggu.
- `dartisan queue:pause database:emails` menghentikan setiap worker
  mengambil job dari queue itu (job yang sedang berjalan tetap selesai)
  sampai `dartisan queue:continue database:emails`; `QueueWorker.pause()` /
  `resume()` melakukan hal yang sama untuk satu worker.
- `Queue.manager.route<SendEmail>(queue: 'emails')` menentukan tujuan satu tipe job,
  di satu tempat. `withoutDelay()` pada dispatch mengabaikan delay yang dideklarasikan
  job.
- `bool get deleteWhenMissingModels => true` membuang job yang modelnya sudah hilang.
  Model yang hilang kini langsung menggagalkan job, seperti di Laravel, bukan
  menghabiskan jatah percobaan.
- `Duration? get debounceFor` hanya menjalankan dispatch terakhir dari satu burst
  dengan `debounceId` yang sama, selama itu setelahnya. `debounceMaxWait` meloloskan
  burst yang panjang, dan job tidak bisa debounced sekaligus unique.

### Memangkas job gagal dan batch

`failed_jobs` dan `job_batches` milik Laravel terus bertambah sampai ada
yang menghapus baris lamanya. Seperti di Laravel, dua command melakukannya,
biasanya dijadwalkan harian:

```dart
void consoleRoutes(Schedule schedule) {
  schedule.command('queue:prune-failed --hours=48').daily();
  schedule.command('queue:prune-batches --hours=48 --unfinished=72').daily();
}
```

- `queue:prune-failed [--hours=24]` menghapus job gagal yang `failed_at`-nya
  lebih dari `--hours` jam yang lalu dan mencetak `N entries deleted.`.
  Dengan koneksi `sync` atau `memory`, job gagal disimpan di memori proses
  tempat job itu gagal, sehingga proses `dartisan` tidak menemukan apa pun
  untuk dihapus.
- `queue:prune-batches [--hours=24]` menghapus batch yang `finished_at`-nya
  lebih dari `--hours` jam yang lalu. `--unfinished=N` juga menghapus batch
  tanpa `finished_at` yang dibuat lebih dari N jam yang lalu, dan
  `--cancelled=N` batch yang dibatalkan (`cancelled_at` terisi) yang dibuat
  lebih dari N jam yang lalu: Laravel membandingkan `created_at` untuk
  keduanya, bukan `cancelled_at`, dan Daravel juga. Masing-masing mencetak
  barisnya sendiri: `N entries deleted.`, `N unfinished entries deleted.`,
  `N cancelled entries deleted.`. Timestamp di `job_batches` berupa detik
  Unix, seperti yang ditulis Laravel. Daravel sendiri tidak men-dispatch
  batch; tabelnya dipertahankan supaya database bisa dipakai bersama
  aplikasi Laravel, atau diambil alih darinya.

Jumlah jam berupa bilangan bulat dari 0 sampai 876000 (100 tahun), ditulis
dengan digit saja (tanpa tanda, tanpa `0x`); nilai lain adalah usage error
(exit code 64) dan tidak menghapus apa pun. `queue:flush --hours` menerima
nilai yang sama, mulai dari 1. Baris yang tepat berada di
batas tetap ada. Batasnya adalah `Clock.now()` dikurangi jumlah jam itu,
sehingga `Clock.travel` menggesernya di test. Baris dihapus 1.000 sekaligus,
seperti di Laravel, setiap potongan dalam statement-nya sendiri, sehingga
tabel yang besar tidak terkunci selama seluruh proses. Dari kode:
`App.make<DatabaseBatchRepository>().prune(before)` (juga
`pruneUnfinished`, `pruneCancelled`), dan
`App.make<QueueManager>().processor.failedJobs.prune(const Duration(hours: 24))`.

## Concurrency

`Concurrency.run` menjalankan beberapa task sekaligus di pool worker isolate yang
sudah hangat, lalu mengembalikan hasilnya sesuai urutan. Ini adalah facade
`Concurrency` Laravel, tanpa memulai satu proses untuk setiap task.

```dart
final [users, orders] = await Concurrency.run<int>([
  () => countLines(userFile),
  () => countLines(orderFile),
], timeout: 30.seconds);
```

Semua task tetap berjalan. Setelah itu kegagalan pertama menurut posisi dilempar
ulang beserta stack trace-nya. Task yang melewati `timeout` gagal dengan
`TimeoutException`. `concurrency` membatasi satu `run`, dan
`Concurrency.maxWorkers` membatasi pool, secara default yang lebih kecil antara
jumlah prosesor dan 4. Dengan `serve --isolates=N`, setiap isolate punya pool
sendiri.
Timeout mulai berjalan saat task diserahkan ke pool, sehingga ikut membatasi
waktu menunggu worker yang sedang dipakai pemanggil lain.
`Concurrency.maxQueue` (default tanpa batas) membatasi jumlah task yang
menunggu worker; lewat dari itu task langsung gagal dengan `StateError`
alih-alih mengantre.
Di bawah `CancellationToken` yang dibatalkan (misalnya job antrean yang
melewati `timeout`-nya), task yang belum diambil worker gagal dengan
`OperationCancelledException` dan tidak pernah mulai; task yang sudah
berjalan dibiarkan selesai, dan run melaporkan kegagalan pertama seperti di
atas.

Task berjalan di isolate lain, dan di sinilah bedanya dengan Laravel, yang
mem-boot aplikasi untuk setiap task:

- Facade tidak berfungsi di sana. Kirim nilai yang dibutuhkan task, lalu kembalikan
  hasilnya.
- Closure mengirim semua yang ditangkapnya, dan closure di dalam fungsi async
  menangkap seluruh scope-nya. `Request` atau socket di scope itu gagal dengan
  `ArgumentError`, jadi buat task di fungsi kecil, atau pakai fungsi static.

`Concurrency.defer` menjalankan task di worker setelah response terkirim, dan
mencatat kegagalannya ke log. Untuk pekerjaan tertunda yang butuh facade, pakai
`Request.defer`.

`Concurrency.runIfLarge(payloadBytes, task)` menjalankan pekerjaan kecil di sini,
karena menyeberang ke worker lebih mahal daripada hasilnya, dan pekerjaan besar di
worker.

Di test, `Concurrency.sync(body)` menjalankan task satu per satu di isolate ini,
dan `Concurrency.fake((fake) async { … })` juga menghitungnya dengan
`assertRanCount` dan `assertDeferredCount`.

### Hasil biner

`Concurrency.runBytes` adalah `run` untuk task yang mengembalikan `Uint8List`:
PDF, CSV, gambar, atau body terkompresi. Hasil berukuran 32 KB atau lebih kembali
sebagai `TransferableTypedData`, disalin sekali di worker lalu dipindahkan ke
pemanggil tanpa salinan kedua. `Response.computed` mengirimnya sebagai body, juga
tanpa salinan:

```dart
final [pdf] = await Concurrency.runBytes([() => renderInvoice(data)]);
return Response.computed(pdf, contentType: 'application/pdf');
```

Kembalikan teks, termasuk JSON, dari `run` sebagai `String`: VM membagikan string
antar-isolate alih-alih menyalinnya, dan itu lebih cepat daripada transfer byte
apa pun. `IsolatePayload.text` dan `IsolatePayload.bytes` menerapkan aturan yang
sama untuk `SendPort` Anda sendiri: kirim `toWire()`, lalu panggil
`IsolatePayload.fromWire` sekali, di handler port penerima. Sebuah transferable
hanya bisa diterima sekali, jadi pesan yang dikirim ke banyak port tetap berupa
`String`.

## Context

`Context` dari Laravel 11 menyimpan data tentang request, job, atau command
yang sedang berjalan. Entri yang terlihat ditambahkan ke setiap record log,
dan semuanya, termasuk entri tersembunyi, ikut terbawa ke job yang di-dispatch
dari sana:

```dart
// Sebuah middleware
Context.add('tenant_id', tenant.id);
Context.addHidden('api_token', token);    // ikut terbawa, tidak pernah di-log

// Nanti di request yang sama, atau di dalam job yang di-queue beberapa menit kemudian
final tenantId = Context.get<int>('tenant_id');
```

`addMany`, `addIf`, `push(key, [values])`, `has`, `forget`, `all()`, dan
padanan `…Hidden`-nya melengkapinya. Setiap request dimulai kosong. Nilainya
harus bisa di-encode ke JSON, seperti data job, dan nilai tersembunyi
disimpan di payload job (tabel `jobs`), jadi jangan taruh secret sungguhan
di sana.

## Penjadwalan

`routes/console.dart` mendeklarasikan jadwal:

```dart
void consoleRoutes(Schedule schedule) {
  schedule.command('reports:send').dailyAt('13:00').onOneServer();
  schedule.job(const PruneTokens()).hourly().withoutOverlapping();
}
```

Jalankan dengan `schedule:work` (berjalan terus) atau `schedule:run` dari
cron; `schedule:list` menampilkan jadwal berikutnya beserta zona setiap
task.

`schedule.command` menerima argumen command sebagai list
(`schedule.command('db:backup', ['--keep=14'])`) atau, seperti di Laravel,
dalam string yang sama (`schedule.command('queue:prune-batches --hours=48')`).
Di bawah `schedule:run`, `schedule:work`, dan `serve`, string yang berisi
spasi dipecah saat task berjalan, seperti shell memecahnya: tanda kutip
mengelompokkan kata, backslash meng-escape, tidak ada yang diekspansi, dan
tidak ada operator shell (`>`, `;`, `|`, `#` diteruskan sebagai argumen
biasa). Tanda kutip yang tidak ditutup, atau backslash di akhir, menggagalkan
task itu dengan `ArgumentError`; task lain tetap berjalan. Task menyimpan
string apa adanya, sebagai namanya di `schedule:list` dan lock
`onOneServer`, dan scheduler yang diberi command runner sendiri menerima
string itu apa adanya.

Saat `SIGTERM`, `schedule:work` (dan scheduler embedded) tidak memulai task
baru dan menunggu task yang sedang berjalan, termasuk yang di background,
paling lama 30 detik (`Scheduler.stop(drain:)`; scheduler embedded memakai
tiga perempat dari shutdown timeout). Lock `withoutOverlapping` dari task
yang masih berjalan setelah itu dilepas dan task tersebut berakhir bersama
prosesnya, alih-alih menghalangi run berikutnya sampai lock-nya kedaluwarsa;
`dartisan schedule:clear-cache` melepas lock overlap yang tertinggal dari
scheduler yang di-kill. Task yang filter-nya (`when`, `skip`), lock-nya, atau
event listener-nya melempar exception dicatat ke log dan dilewati
(`ScheduledTaskSkipped` dengan alasan `error`), dan task lain di menit itu
tetap berjalan. Seperti di Laravel, lock `onOneServer` memakai ekspresi dan
nama task serta menit saat run dimulai, sehingga task lambat sebelumnya
tidak bisa menggesernya ke menit berikutnya di satu server; job tanpa nama
dari class yang sama dibedakan lewat datanya, dan closure tanpa nama
membutuhkan `named(...)`.

Ekspresi cron dibaca dalam `SCHEDULE_TIMEZONE` (`app.schedule_timezone`
dari Laravel), atau dalam UTC bila tidak di-set, kecuali sebuah task
menyebut zonanya sendiri. Laravel jatuh ke `APP_TIMEZONE`; Daravel 1.x
tidak, sehingga upgrade tidak pernah menggeser jadwal yang ada, dan
`dartisan doctor` memperingatkan bila `APP_TIMEZONE` bukan UTC sementara
`SCHEDULE_TIMEZONE` kosong. `schedule:list --timezone=Asia/Jakarta`
menampilkan jadwal berikutnya dalam zona itu.

```dart
schedule.command('reports:send').dailyAt('08:00').timezone('Asia/Jakarta');
schedule.job(const Digest()).dailyAt('09:00').timezone('America/New_York');
schedule.call(sync).hourly().timezone(7.hours); // offset tetap
```

Zona IANA mengikuti daylight saving time seperti Laravel: waktu yang
terlewati saat jam dimajukan berjalan sebanyak itu lebih lambat (02:30
berjalan pukul 03:30), dan waktu yang berulang saat jam dimundurkan berjalan
dua kali. (Ini mengasumsikan perubahan jam paling banyak 3 jam dan berjarak
lebih dari 3 jam, seperti semua aturan DST saat ini; perubahan sekali jalan
seperti lompatan 24 jam Samoa pada 2011 bisa meleset satu kali.) Database
zona dikompilasi ke dalam biner (sekitar 0,5 MB, dengan nama alias yang
diterima PHP: `UTC`, `GMT`, `US/Eastern`, ...); nama zona yang tidak dikenal
melempar exception saat boot, dan `dartisan lint` melaporkannya
(`invalid_timezone`).

## Padanan Laravel

Bagian lain dari Laravel yang ikut didukung, beserta API yang bisa dicari di pub.dev.

| Laravel | Daravel | API | Catatan |
| :-- | :-- | :-- | :-- |
| `Cache::flexible($key, [$fresh, $stale], fn)` | `await Cache.flexible(...)` | `Cache.flexible` |  |
| `SendEmail::dispatch()->withoutDelay()` | `.withoutDelay()` | `PendingDispatch.withoutDelay` |  |
| `public $deleteWhenMissingModels = true` | `bool get deleteWhenMissingModels => true` | `Job.deleteWhenMissingModels` |  |
| `#[DebounceFor(60)]` | `Duration? get debounceFor => ...` | `Job.debounceFor` |  |
| `(new WithoutOverlapping($key))->shared()` | `WithoutOverlapping(key, shared: true)` | `WithoutOverlapping.shared` |  |
