<!-- source: background.md -->
<!-- sha256:c5bf5cb3fd47 -->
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
<!-- sha256:aba857d4e661 -->

Store: `process` (bawaan: dibagi semua isolate server melalui
coordinator), `memory` (per isolate, LRU), `file`, dan `database` (tabel
`cache` dari Laravel).
`Cache.remember`, `flexible` (stale-while-revalidate), `increment`, `pull`,
dan `lock` (atomic lock, gagal tertutup) mengikuti Laravel.
Lock pada store `file` berlaku antar-proses yang berbagi direktorinya
(berkas lock) dan antar-isolate di setiap proses (coordinator), diambil dan
dilepas di keduanya sekaligus; biayanya beberapa milidetik per acquire dan
release (sekitar 2,5 ms di Linux, 5,5 ms di Windows).
`add`, `increment`, `decrement`, dan `touch` pada store `file` berjalan
sebagai satu langkah bagi semua pemanggil di mesin itu: isolate sebuah
server, proses-prosesnya, queue worker, dan perintah `dartisan`. Pemanggil
key yang sama bergiliran, key lain tidak ikut menunggu, dan pemanggil yang
mati tidak meninggalkan lock. Satu giliran makan waktu kurang dari satu
milidetik, dan penyerahannya ke isolate atau proses lain satu atau dua
milidetik lagi, jadi key yang dihitung di setiap request lebih cepat di
`process` atau Redis. `replace` dan `forget` untuk key yang sama punya
gilirannya sendiri, jadi yang sudah dilupakan tidak ditulis kembali oleh
`replace`, seperti di setiap store. `put` dan `replace` tidak
menunggu giliran keempat operasi pertama: `increment` atau `touch` pada saat
yang sama bisa menimpanya dengan nilai yang sudah dibacanya. `flush` pada store
`file` juga tidak menunggu giliran: `replace` pada saat yang sama bisa menulis
kembali key-nya.
Lock pada store `process` dan `memory` berakhir menurut waktu yang sudah
berjalan, juga ketika jam sistem disetel di tengahnya; jadi jam yang dimajukan
tidak menyerahkan lock pada store `file` ke isolate lain di server yang sama.
Antar-proses, berkas lock, seperti baris pada store `database`, menyimpan jam
berakhirnya: jam yang dimajukan melewatinya menyerahkan lock itu ke proses lain
sementara pemegangnya masih bekerja, dan jam yang dimundurkan menahan lock yang
tidak dilepas selama itu pula. Biarkan layanan waktu menggeser jam pelan-pelan
(slew), bukan menyetelnya.
`increment` pada store
`database` hanya menghitung bilangan bulat (digit, atau bilangan bulat yang
tersimpan sebagai angka) dan selebihnya tidak menyentuh nilai lalu melempar
galat, sedangkan Laravel menjawab `false`; store `memory`,
`process`, dan `file` membuang pecahan (3.7 dihitung 3) dan menghitung nilai yang
bukan angka sebagai 0. Itu termasuk string `'5'`, yang dihitung 5 oleh store
array dan file Laravel.
Kolom `key` dan `owner` lock pada store `database` menampung 255 karakter:
kunci yang lebih panjang, termasuk `CACHE_PREFIX`, ditolak dengan
`ArgumentError` oleh setiap penulisan kecuali `touch` dan `replace`, yang
tidak menemukan apa-apa di bawahnya (pakai hash dari kunci yang panjang). Nilai
cache tidak dibagi antara Laravel dan Daravel (masing-masing punya
serialisasi sendiri): beri masing-masing `CACHE_PREFIX` sendiri pada tabel
bersama.
Kedua tabel ini menyimpan detik utuh, seperti di Laravel: nilai cache bisa
berakhir sampai satu detik sebelum `ttl`-nya habis, di keduanya. Akhir sebuah
lock di sini dibulatkan ke atas, jadi lock bertahan selama `ttl`-nya penuh
dan sampai satu detik lebih; lock yang diambil Laravel bisa berakhir sampai
satu detik lebih awal.
Di store `process`, lock yang diberikan coordinator setelah jawabannya
timeout langsung dilepas alih-alih tertahan sampai TTL-nya habis, dan
`lock.block` menganggap percobaan itu tidak berhasil lalu mencoba lagi. Jawaban
yang memakan waktu selama `ttl` lock-nya adalah `false`, untuk `acquire`
maupun `refresh`: lock itu sudah habis di perjalanan. Baca atau tulis yang
timeout tidak dikerjakan belakangan, sehingga tidak ada tulisan yang masuk
setelah lock yang melindunginya dilepas; `forget` dan `flush`, juga dari tag, tetap
dikerjakan walau terlambat.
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
  sendiri (satu isolate, command, test), pembacaan memberi objek yang
  disimpan, seperti pada `memory`: jangan mengubahnya setelah menyimpan
  atau membacanya. Dengan beberapa isolate setiap pembacaan adalah
  salinan, juga di isolate yang menyimpannya, kecuali bila
  `CACHE_PROCESS_L1_TTL` diisi: salinan dekat lalu menjadi satu objek yang
  dipakai bersama oleh semua pembacaan di isolate itu, dan di isolate yang
  menyimpan nilainya, objek itulah yang disimpan tadi, jadi aturan yang
  sama berlaku. Nilai yang tidak bisa dikirim antar-isolate (closure,
  socket) gagal bila ada beberapa isolate, saat itu juga, dengan error
  dari pengirimannya.
- Penyimpanan ini menyimpan `CACHE_PROCESS_MAX_ENTRIES` (10 000) nilai
  untuk seluruh server. Bila penuh, nilai yang kedaluwarsa dibuang lebih dulu;
  bila tidak ada, yang paling lama tidak dipakai.

Lock, tag, `increment`, `remember`, `flexible`, denylist JWT, dan sesi
driver `cache` berjalan di atasnya sama seperti di `memory`; sesi membaca
melewati salinan dekat `CACHE_PROCESS_L1_TTL`, sehingga logout di satu
isolate langsung terlihat di isolate lain.
`CACHE_STORE=memory` menyimpan nilai setiap isolate di isolate itu, seperti
bawaan sebelum 1.30; `APP_ISOLATES=auto` lalu menahan server pada satu
isolate ([Operasional](operations.md#app_isolatesauto)).

Nilai yang Anda dapat dari `get`, `remember`, `rememberForever`, dan
`flexible` boleh Anda ubah tanpa terlihat pemanggil lain pada store yang
menyimpan JSON (`redis`, `file`, `database`, dan `process` untuk nilai
berbentuk JSON), baik nilai itu sudah tersimpan, Anda yang menghitungnya,
maupun Anda menunggu pemanggil lain yang menghitungnya; `memory`, `tiered`,
dan `process` untuk nilai lain bisa memberi semua pemanggil satu objek yang
disimpannya, jadi salin dulu sebelum mengubahnya.
Pemanggil yang menunggu mendapat salinan dengan tipe yang sama seperti hasil
callback, termasuk objek dari kelas Anda sendiri, dibuat seperti pesan ke
isolate lain: model di dalamnya memakai database aplikasi, juga bila dimuat
lewat `DatabaseManager` lain. Nilai yang tidak bisa dikirim ke isolate lain
(misalnya karena memegang socket) tetap menjadi satu objek bagi semua yang
menunggu.

`Cache.flexible` menyajikan nilai stale sementara satu refresh di latar
belakang per key berjalan. Jika refresh itu gagal, error-nya dicatat di log
(pemanggil sudah mendapat nilainya) dan key tersebut tidak di-refresh lagi
selama 5 detik, sehingga loader yang gagal tidak dijalankan di setiap
request; setelah jendela stale berakhir, atau bila belum ada yang
tersimpan, nilainya dihitung inline dan error-nya sampai ke pemanggil.
Refresh yang tidak pernah selesai menahan refresh berikutnya untuk key itu
selama 15 menit. Refresh melihat key itu sekali lagi sebelum menyimpan, dan
membuang hasilnya bila key itu sementara itu sudah ditulis atau dihapus.
Refresh tetap menulis terakhir bila perubahan itu jatuh di antara pembacaan
ini dan penulisannya, dan mengembalikan key yang sudah dihapus bila nilainya
kedaluwarsa selama refresh menghitung.
`Cache.remember` membiarkan satu pemanggil
menghitung nilai yang hilang: miss yang bersamaan dalam satu isolate
berbagi perhitungan itu, dan pemanggil di tempat lain mengecek nilainya
(awalnya setiap 10 ms, hingga setiap 100 ms) sampai nilai itu tersimpan
atau batas waktu lock habis, yang melempar `LockTimeoutException`.
`Cache.flexible` menghitung nilai yang hilang dengan cara yang sama. Pada
keduanya, pemanggil di dalam `DB.transaction` menghitungnya sendiri, tanpa
lock: pemanggil yang akan ditunggunya bisa saja membutuhkan koneksi yang
dipegang transaksi itu. Ambil nilai yang mahal sebelum transaksi dimulai, di
sana miss yang bersamaan berbagi perhitungan. Di Laravel, callback `flexible`
dijalankan oleh setiap pemanggil yang mengalami miss.
Batas waktu lock adalah 10 detik
(`Cache.store().remember(..., lockTimeout: 30.seconds)`, begitu juga
`flexible`): sesuaikan dengan waktu yang dibutuhkan callback. Selama callback
berjalan, lock-nya diperpanjang, paling lama 30 kali batas waktu itu,
sehingga callback yang lambat tidak dijalankan untuk kedua kalinya di tempat
lain, kecuali bila ia membuat isolate-nya sibuk lebih lama dari batas waktu
itu tanpa meng-await apa pun. Karena itu, callback yang tidak pernah selesai,
misalnya request ke layanan lain tanpa timeout, menahan key-nya selama lima
menit tersebut: pemanggil di tempat lain mendapat error sampai saat itu, dan
pemanggil di isolate yang sama yang datang selama itu ikut menunggu selama
callback-nya berjalan, tanpa akhir. Beri timeout pada apa pun yang ditunggu
callback.

Store yang menyimpan JSON (`redis`, `file`, `database`) mengembalikan koleksi
tanpa tipenya: `List<Map<String, Object?>>`, yaitu hasil
`DB.table(...).get()`, dibaca sebagai `List<dynamic>`. Bila yang diminta
adalah yang bertipe, `Cache.flexible` dan `Cache.remember` tidak pernah
menemukannya dan menghitung ulang di setiap panggilan; `flexible` mencatat
peringatan tentang ini di log. Minta yang tanpa tipe, lalu cast:

```dart
final rows = await Cache.flexible<List<Object?>>(
  'stats',
  (1.minutes, 10.minutes),
  () => DB.table('stats').get(),
);
final typed = rows.cast<Map<String, Object?>>();
```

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

`acquire` dan `refresh` juga menjawab `false` bila store membutuhkan waktu
selama umur lock itu (disk yang lambat, perintah SQL yang menunggu): lock itu
sudah berakhir, dan pihak lain mungkin memegangnya. Pilih `ttl` yang jauh di
atas waktu yang mungkin dibutuhkan satu penulisan.

`Cache.flush()` dan `dartisan cache:clear` menghapus nilai tetapi
mempertahankan lock, seperti store array dan database di Laravel, sehingga
clear di production tidak menyerahkan lock yang sedang dipegang kepada
pemegang kedua; `Cache.flushLocks()` dan `cache:clear --locks` melepasnya.
Ini berlaku untuk setiap store, termasuk `redis` dan `tiered`, juga ketika
lock dan nilai berada di satu database Redis
([Redis](redis.md)). Pada store dari package lain
yang tidak mengimplementasikan `LockFlushingCacheStore`, `flushLocks`
melempar `UnsupportedError`, dan `cache:clear --locks` tidak menghapus apa
pun lalu keluar dengan kode 1.
Store `database` dan `file` menghapus entri yang kedaluwarsa saat entri itu
dibaca; key yang ditulis sekali dan jarang dibaca lagi (jendela rate limit,
id token yang dicabut) dihapus oleh `dartisan cache:prune-expired [store]`
(jadwalkan setiap jam), oleh lotre pada 2 dari 100 penulisan database
(seperti Laravel membersihkan `cache_locks`), dan oleh proses latar belakang
file store paling sering sekali per jam. File kosong di `mutex/` milik store
`file` adalah lock-nya: paling banyak 1.025, berapa pun jumlah key-nya, dan
tidak pernah dihapus.

Store `file` menulis entri ke file sementara lalu me-rename-nya, sehingga
proses yang crash atau disk yang penuh menyisakan entri lama, tidak pernah
separuh entri baru. Store ini tidak menunggu disk: listrik yang padam dapat
menghilangkan penulisan beberapa detik terakhir atau meninggalkan file yang
rusak. `get` dan `remember` menganggap file seperti itu tidak ada, dan `put`
berikutnya menggantinya. `getStrict` melempar `DamagedCacheEntryException`,
dan `add` menjawab `false`, karena key itu pernah ada, sampai umur file
melewati `ttl` yang diberikan (tanpa `ttl`: sampai ada `put` atau
`forget`); penghitung mulai lagi dari awal.
`FileStore.putDurably` menunggu disk (satu `fsync` atau lebih), untuk
sedikit entri yang tidak boleh hilang.

## Event
<!-- sha256:602a793b9738 -->

`Event.listen<OrderShipped>((event) async {...})` atau kelas listener di
`bootstrap/listeners.dart`. `Event.dispatchAfterCommit` menunggu transaksi
yang sedang berjalan. Listener yang di-queue berjalan melalui queue.

## Queue
<!-- sha256:f3e5fda124a1 -->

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
(`JobDefinition('publish-post', (json) => PublishPost(...))`), karena Daravel
tidak memakai reflection. Driver: `sync`, `database` (tabel `jobs` /
`failed_jobs` dari Laravel), dan `memory`. Retry, backoff, timeout, unique job,
job middleware, `queue:work`, `queue:failed`, `queue:retry`, dan
`queue:restart` didukung. Dispatch di dalam transaksi secara default ditunda
sampai commit. Driver `sync` menjalankan job di dalam dispatch-nya dan tidak
pernah mencobanya lagi: seperti di Laravel, job gagal pada exception
pertamanya, berapa pun `tries` atau `retryUntil`-nya. Berbeda dengan Laravel,
dispatch-nya tidak melempar exception itu: job dicatat gagal dan `dispatch`
selesai. Job berjalan di isolate yang men-dispatch: loop yang men-dispatch
lewat driver ini tanpa I/O nyata (me-retry job yang langsung gagal lagi pada
store di memori) dapat membuat isolate sibuk dengan microtask, sehingga timer
di sekitar loop itu (`timeout`, batas waktu) baru menyala setelah loop selesai.

### Percobaan, timeout, dan `retry_after`
<!-- sha256:8e64cfe54460 -->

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
  Queue Redis menjanjikan hal yang sama, paling sedikit sekali dan bukan
  tepat sekali, begitu pula `queue:retry` di sana: retry yang jawaban atau
  commit-nya hilang setelah push meninggalkan catatannya di `failed_jobs`,
  dan retry berikutnya menjalankan job itu lagi.
- Job yang gagal untuk selamanya ditulis ke `failed_jobs` lebih dulu, lalu
  dihapus dari antreannya, dalam satu transaksi bila antrean dan
  `failed_jobs` adalah tabel pada koneksi yang sama; Laravel menghapusnya
  lebih dulu. Bila penulisan itu gagal (tabelnya tidak ada, database
  menolak), job tetap di antreannya dan berjalan lagi setelah `retry_after`,
  dan worker mencatat galatnya di level `error` (paling banyak satu entri
  per menit, dengan jumlah yang terlewat), jadi pasang alert pada entri itu.
- Di Redis penghapusan itu langkah tersendiri, dan jawabannya bisa hilang.
  Worker lalu bertanya sekali lagi. Job yang saat itu sudah dipegang worker
  lain dibiarkan pada worker tersebut: catatannya ditarik kembali dan tidak ada
  kegagalan yang diumumkan. Bila jawabannya kembali tidak datang, atau job itu
  sudah tidak ada, tidak ada yang bisa memastikan apa yang terjadi dengannya.
  Worker lalu mempertahankan catatannya dan mengumumkan kegagalan, karena kabar
  yang datang dua kali lebih baik daripada yang tidak pernah datang. Jadi
  listener `JobFailed`, dan `failed()` milik job, harus tahan terhadap:
  - kegagalan yang sama lebih dari sekali;
  - kegagalan job yang masih ada di antrean, atau yang sudah diselesaikan
    worker lain: `JobProcessed` bisa datang sebelum atau sesudahnya;
  - tidak dipanggil sama sekali, bila worker mati setelah menulis catatan, atau
    bila job sudah di-retry orang dan diambil worker sebelum worker pertama
    sempat bertanya lagi.

  Buat panggilan kedua tidak berbahaya (`uuid` pada event menunjukkan job-nya),
  dan jangan lakukan di `failed()` hal yang keliru bila job itu ternyata
  selesai: tanyakan ke database apakah pesanan sudah dibayar sebelum
  membatalkannya. `queue:retry` menolak job seperti itu selama masih ada di
  antrean, dan menjalankannya lagi setelah worker lain menyelesaikannya.
- `tries` menghitung setiap reservasi, termasuk release oleh middleware
  (`WithoutOverlapping`, `RateLimitedJob`) atau `ctx.release()`. Seperti di
  Laravel, worker yang mati juga menghabiskan satu percobaan, bahkan sebelum
  handler dimulai: dengan `tries: 1` (bawaan), job seperti itu gagal tanpa
  pernah dijalankan. Job yang
  direservasi lagi setelah percobaan terakhirnya gagal dengan
  `MaxAttemptsExceededException` tanpa dijalankan, seperti di Laravel, begitu
  pula job yang direservasi setelah `retryUntil`-nya lewat
  (`queue:retry` memulai lagi jangka waktu itu); job yang
  di-release sampai sebuah lock bebas membutuhkan `tries` (atau `retryUntil`)
  yang mencakup waktu tunggu itu. `int? get maxExceptions` menggagalkan job
  setelah exception sebanyak itu, berapa pun sisa percobaannya. Di antrean
  database, `tries: 0` (tanpa batas) berakhir pada 255 percobaan, nilai
  terbesar yang dapat ditampung kolom `attempts` Laravel (`TINYINT
  UNSIGNED`): job yang direservasi sesering itu gagal dengan
  `MaxAttemptsExceededException` tanpa dijalankan, dan job di belakangnya
  tetap berjalan (increment Laravel gagal di titik itu pada MySQL).
- Job yang memanggil `ctx.release(delay)` lalu melempar exception, atau kehabisan
  waktu, menunggu selama `delay` itu, bukan selama `backoff`-nya, seperti di
  Laravel. Pada percobaan terakhirnya job itu gagal.
- `queue:retry all` membiarkan di `failed_jobs` job yang tidak bisa dikembalikan
  ke antrean, misalnya job di koneksi queue yang tidak dimiliki aplikasi ini,
  menyebutnya di stderr, lalu melanjutkan ke job lainnya. Exit code-nya lalu 1.
- Selama store untuk lock `WithoutOverlapping` mati, job yang memakainya tidak
  berjalan. Setiap percobaan lalu menunggu 5 detik sebelum percobaan
  berikutnya, makin lama sampai satu menit (atau `backoff` milik job bila itu
  lebih panjang), dan tidak dihitung ke `maxExceptions`. Tetap saja itu satu
  percobaan: `tries` (atau `retryUntil`) menentukan seberapa lama gangguan
  yang dapat dilewati job tersebut. `RateLimitedJob` sementara itu menghitung
  di memori worker sendiri.
- `timeout` berlaku untuk seluruh percobaan, seperti di Laravel: middleware
  job ikut dihitung, dan middleware yang menunggu selamanya menggagalkan atau
  me-release job seperti handler yang demikian. Handler dari percobaan yang
  dihentikan saat masih di middleware tidak dimulai lagi. Middleware di
  sekeliling handler yang melewati timeout menerima
  `TimeoutExceededException` dari `next()`, dan punya 5 detik untuk
  bersih-bersih. Percobaan itu tetap percobaan yang kehabisan waktu bila
  middleware menangkapnya, atau melempar exception lain: hanya `ctx.delete()`
  di sana yang membuang job. Job yang memanggil `ctx.delete()` lalu melempar
  exception juga tetap terhapus.
- Listener `JobProcessing`, `JobProcessed`, `JobExceptionOccurred`, dan
  `JobFailed`, serta `failed()`, mendapat waktu di luar itu: setiap event, dan
  hook tersebut, ditunggu selama `timeout` job (atau `--timeout`, bila worker
  memakainya), dan paling sedikit satu menit.
  Setelah itu worker mencatat error dan melanjutkan tanpa menunggunya, seperti
  ketika salah satunya melempar exception.
  Di bawah Horizon waktu itu berakhir lebih awal: Horizon membunuh worker yang
  job-nya belum selesai pada `timeout` ditambah `HORIZON_KILL_GRACE`, dihitung
  sejak reservasi, termasuk listener-nya.
- `timeout` bersifat kooperatif: ia menandai job dan membatalkan apa pun
  yang memeriksa `ctx.cancelled` atau token pembatalan, tetapi tidak
  menghentikan kerja sinkron yang berat CPU.
- Pekerjaan yang dibatalkan tetap menuntaskan hal yang wajib tuntas:
  `lock.release()`, callback `DB.afterRollback`, callback milik transaksi
  yang sudah di-commit, dan pekerjaan yang ditunggu pihak lain (`compute`
  milik `Cache.remember`, penyegaran latar belakang `Cache.flexible`).
  Bungkus pembersihan milik Anda sendiri yang menjalankan query:
  `await CancellationToken.uncancellable(() => row.delete())`.
- Langkah yang harus terjadi bersama dibungkus `CancellationToken.unbroken`,
  misalnya menagih pembayaran lalu menyimpan barisnya: pembatalan di antara
  dua langkah tidak lagi menghentikan sisanya, dan pekerjaan yang sudah
  dibatalkan tidak menjalankan satu pun. `syncRoles`, dispatch, dan perubahan
  lain di Daravel yang terdiri dari beberapa langkah berjalan dengan cara ini.
  Ini berlaku untuk transaksi yang dibuka di dalamnya. Transaksi yang dibuka di
  luarnya langsung di-rollback saat pembatalan, apa pun yang sedang berjalan di
  dalamnya: langkahnya tetap berlanjut, tetapi yang ditulis ke transaksi itu
  gagal atau hilang, sehingga pembayaran tertagih tanpa barisnya. Tulis
  `unbroken(() => DB.transaction(...))`, bukan sebaliknya.
- Job di antrean `sync` yang di-dispatch oleh pekerjaan yang kemudian
  dibatalkan ikut dibatalkan, lalu dicatat sebagai gagal. Bila di-dispatch
  setelah pembatalan, job itu ditolak dengan `OperationCancelledException`.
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
  di-rollback dengan `OperationCancelledException` alih-alih di-commit.
  Query, `Cache.lock`, request `Http`, atau dispatch berikutnya melempar
  exception itu dan tidak melakukan apa pun. Hanya dispatch dari
  `DB.transaction` yang sudah di-commit yang tetap masuk antrean, karena
  perubahan yang menyertainya memang sudah tersimpan. Query yang sedang
  berjalan dihentikan di PostgreSQL, MySQL, dan MariaDB, dan koneksi request
  `Http`-nya ditutup. `token.remaining` adalah sisa waktunya, untuk klien
  yang punya timeout sendiri. `WithoutOverlapping` menahan lock-nya sampai
  `expiresAfter`. Worker yang job-nya timeout lalu di-release berhenti dengan
  exit code 1, sehingga process manager menjalankan worker baru. Begitu juga
  bila store antreannya sedang mati sehingga job itu tidak bisa di-release
  maupun digagalkan: job-nya tetap direservasi sampai
  `retry_after`, lalu dijalankan lagi bila masih punya sisa percobaan. Jeda
  antara dua start juga diatur process manager (lihat unit-unitnya di
  [Deployment](deployment.md)). Worker yang
  berakhir karena alasan lain (`--max-time`, sinyal stop) juga tidak menunggu
  handler seperti itu: setelah aplikasinya ditutup, prosesnya berakhir,
  beserta apa pun yang masih dikerjakan handler itu. Hal yang sama berlaku
  untuk setiap command yang job-nya melewati timeout.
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
  - Bersamaan dengan kill itu master meminta queue menahan reservasi job
    selama `QUEUE_RETRY_AFTER` sekali lagi: selama itulah waktunya untuk
    memutuskan dan menandai job, sedekat apa pun kill itu dengan akhir
    reservasinya. Queue database dan Redis bisa melakukannya
    (`ExtendingQueueDriver`). Dengan driver lain, atau bila signal store tidak
    menjawab dalam waktu itu, job dibiarkan sampai `QUEUE_RETRY_AFTER`,
    sehingga master tidak pernah melepas reservasi yang mungkin sudah
    dipegang worker lain. Dalam hal itu tidak ada tanda:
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
  - Hanya worker idle yang berhenti menjawab yang dibunuh setelah empat
    heartbeat (lease-nya). Worker melaporkan job begitu driver
    mereservasinya, sebelum `fromJson`: worker yang terblok di `fromJson`
    sudah dikenal menjalankan job itu dan dinilai dengan timeout job, seperti
    job yang sedang berjalan. Yang tersisa hanya celah di dalam I/O
    driver sebelum pop kembali, tanpa kode aplikasi di sana.
  - `HORIZON_HEARTBEAT_MS` di bawah beberapa ratus milidetik membuat worker
    sehat dibunuh pada host yang sibuk (lease-nya hanya empat heartbeat);
    `dartisan doctor` dan boot memberi peringatan di bawah 250 ms di luar
    `APP_ENV=testing`.
  - Batas di master dihitung dari saat job *direservasi*, sama dengan
    `retry_after` driver; margin hanya cadangan untuk master yang terlambat
    memutuskan dan untuk pembunuhan itu sendiri (sekitar 0,1 ms). Timeout
    processor dihitung dari awal middleware, jadi batas master lebih awal
    sebesar `fromJson` dan listener `JobProcessing`; `HORIZON_KILL_GRACE`
    menutup selisih normal.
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
  setelah `QUEUE_RETRY_AFTER` (90 detik). Sejak mengambil sebuah job, worker
  memperpanjang reservasinya setiap setengah `retry_after`, sehingga job yang
  lama, atau yang menunggu listener `JobProcessing` yang lambat, tidak
  dijalankan dua kali sekaligus. Sebelum handler dimulai, perpanjangan itu
  berlangsung paling lama selama listener ditunggu (`timeout` job tersebut,
  sedikitnya satu menit); begitu pula selagi
  listener `JobExceptionOccurred` berjalan, sebelum kegagalan dicatat atau job
  di-release. Job dari worker yang
  berhenti merespons menunggu `retry_after`. Seperti di Laravel, jaga
  `QUEUE_RETRY_AFTER` di atas `timeout` job yang paling lama: worker
  memperingatkan bila timeout sebuah job (atau `--timeout`) tidak di
  bawahnya. Di Redis dan antrean database, worker yang tetap kehilangan
  reservasinya (handler yang memblokir isolate-nya melewati `retry_after`,
  sehingga perpanjangan tidak sempat berjalan) tidak lagi menghapus atau
  me-release job yang sudah diambil worker lain: pemanggilannya tidak
  berbuat apa-apa, dan worker mencatat satu peringatan per job ("ran past
  retry_after"). Worker itu juga tidak memulai job seperti ini, tidak mengirim
  `JobProcessed` untuknya, dan membiarkan kunci uniknya dipegang worker yang
  memegang job itu. Di Redis hal ini berlaku pula untuk job yang sementara itu
  baru dikembalikan ke antrean. Percobaannya sudah terpakai: job dengan
  `tries: 1` lalu gagal dengan `MaxAttemptsExceededException` tanpa pernah
  berjalan. Setiap percobaan tambahan menutup satu kehilangan seperti itu;
  berapa pun jumlahnya tidak menjamin bahwa sebuah job berjalan. Bila saat itu
  worker lain tersebut sudah selesai, job-nya
  sudah tidak ada di antrean, sama seperti setelah `queue:clear`, dan keduanya
  mengirim `JobProcessed` (juga bila worker lain itu menggagalkannya). Bila job
  worker seperti ini gagal, ia tidak mengumumkan apa-apa (`failed()`,
  `JobFailed`): itu urusan worker yang lain. Naikkan `retry_after` di atas job
  terlama bila Anda melihatnya. Antrean database Laravel hanya memeriksa bahwa
  barisnya ada.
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
  Di dalam `DB.transaction` yang commit-nya ditunggu job itu, kegagalan mengambil
  unique lock juga me-rollback transaksinya dengan error tersebut, seperti
  exception dari dispatch di Laravel: tanpa itu, perubahannya di-commit tetapi
  job-nya tidak ada. Jika transaksi boleh di-commit tanpa job itu, nyatakan
  dengan `Queue.dispatch(job).ignore()` atau `catchError` Anda sendiri. `then` atau
  `whenComplete` pada dispatch juga dianggap sudah menanganinya, jadi await-lah.
  `Queue.push`, mail, atau notification tidak bisa menyatakannya: yang masih
  berjalan saat body selesai, lalu gagal sebelum commit, me-rollback
  transaksinya, apa pun yang menangani future-nya. Push yang gagal setelah
  commit tidak bisa membatalkannya: `DB.transaction` melempar error-nya, dan
  event `JobPushFailedAfterCommit` dikirim. Seperti di Laravel, proses yang mati
  di antara commit dan push kehilangan job itu, dan meninggalkan kunci uniknya
  sampai `uniqueFor` berakhir: bila antrean berada di database yang sama,
  `beforeCommit()` menjadikan job bagian dari transaksinya.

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
  Selama flag `queue:pause` tidak bisa dibaca, yang terakhir dibaca worker
  tetap berlaku; yang belum pernah terbaca dianggap tidak di-pause. Di
  PostgreSQL, `LISTEN` yang tidak bisa dibuka, atau yang terputus, dibuka
  lagi 30 detik kemudian (`DatabaseQueue(listenRetry:)`); sementara itu
  worker melakukan polling.
- Bila sebuah job gagal karena yang dibutuhkannya sedang tidak ada (database,
  Redis, dan apa yang Anda sebut dengan `exceptions.unavailable<T>()`), worker
  menunggu sebelum mengambil job berikutnya: selama `--sleep`, dan lebih lama
  untuk setiap job berikutnya yang berturut-turut gagal dengan cara itu, seperti
  di atas. Job itu sendiri sudah memakai satu percobaan. Tanpa jeda ini, outage
  beberapa detik menghabiskan semua percobaan dari semua job yang antre di
  tempat lain, misalnya di Redis. Dengan `--stop-when-empty` worker berakhir di
  situ dan meninggalkan job lainnya untuk worker berikutnya. Worker Laravel
  berakhir dalam kedua keadaan itu, lalu process manager menjalankannya lagi.
- Push yang gagal melepas unique lock yang diambilnya, sehingga dispatch
  berikutnya dari unique job tidak dilewati. Bila koneksi ke database terputus
  di tengah push, job-nya bisa saja sudah masuk queue, dan dispatch berikutnya
  memasukkan satu lagi. Dispatch debounced baru menggantikan dispatch
  sebelumnya setelah ia sendiri masuk queue: bila push-nya gagal, yang
  sebelumnya tetap berjalan; bila store gagal tepat setelah push, hal itu
  dicatat di log dan keduanya bisa berjalan; di dalam transaction pada koneksi
  tabel cache, bila itu bukan koneksi default, error-nya dilempar sehingga
  transaction itu di-rollback. Bila penyimpanan lock saat itu juga mati (queue
  dan lock berada di satu database yang hilang tepat setelah commit),
  order-nya tersimpan, job-nya tidak masuk queue, dan unique lock-nya untuk
  sementara tetap ada. Dispatch berikutnya untuk order itu di isolate yang
  sama tetap masuk queue. Untuk isolate lain, isolate tadi mencoba melepas
  lock-nya lagi selama satu jam, setiap kali ia melakukan push atau worker-nya
  mencari job. Bila ia berhenti sebelum itu, atau tidak melakukan keduanya,
  lock-nya tetap ada sampai `uniqueFor` lewat, dan dispatch di tempat lain
  dilewati sampai saat itu, selama setahun bila job tidak menetapkan
  `uniqueFor`.
- Di queue Redis, seperti di queue database, job yang payload-nya tidak bisa
  di-decode dihapus dan dicatat di `failed_jobs`.
- Unique job yang selesai mengembalikan lock-nya bersama barisnya bila queue dan
  lock ada di satu database, dan sebelum job-nya dihapus bila tidak, seperti di
  Laravel. Worker yang dibunuh di antaranya meninggalkan job yang berjalan lagi,
  bukan id yang terus dilewati. Bila lock store sedang tidak terjangkau, atau
  tidak menjawab dalam lima detik, job-nya tetap dihapus: worker mencatat satu
  peringatan berisi job dan key-nya, lalu mencoba melepasnya lagi selama satu
  jam, selama worker itu masih mengambil job. Dispatch
  yang dilewati karena lock-nya dipegang dicatat di level `notice`, sekali per id
  dan per jam di setiap isolate, dan selebihnya di level `debug`.
- `queue:clear` mengembalikan kunci unik dari job yang masih menunggu, yang
  tidak dilakukan Laravel; job yang sedang direservasi worker menyimpan
  kuncinya sampai selesai. Bila worker itu mati, atau tidak dapat memberi tahu
  antrean bagaimana job itu berakhir, sebelum mengembalikan kuncinya, tidak ada
  lagi yang mengembalikannya: kunci itu tetap ada sampai `uniqueFor` lewat,
  setahun bila job tidak mengaturnya. Job yang di-push sementara itu tetap
  ada, beserta kuncinya, pada antrean `database`; di Redis job itu tetap ada,
  atau terhapus dan kuncinya dikembalikan. Reservasi yang lebih tua dari
  `retry_after` dihitung sebagai job yang menunggu: worker yang memblokir
  isolate-nya selama itu mungkin masih menjalankannya, dan id yang sama lalu
  dapat di-dispatch di sampingnya.
- `serve` menolak `QUEUE_UNIQUE_LOCK_STORE=memory` dengan beberapa isolate
  atau dengan queue worker embedded: setiap isolate akan menyimpan lock-nya
  sendiri.
- `queue:work --memory=128` menghentikan worker dengan exit code 12 begitu
  prosesnya memakai sebanyak itu megabyte, seperti `--memory` di Laravel
  (tanpa batas secara default, juga dengan `0`).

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
- `dartisan down` menahan setiap worker sampai `dartisan up`, kecuali yang
  dijalankan dengan `queue:work --force`
  ([Mode maintenance](deployment.md#mode-maintenance)).
- `Queue.manager.route<SendEmail>(queue: 'emails')` menentukan tujuan satu tipe job,
  di satu tempat. `withoutDelay()` pada dispatch membatalkan `delay(...)`-nya.
- `bool get deleteWhenMissingModels => true` membuang job yang modelnya sudah hilang.
  Model yang hilang kini langsung menggagalkan job, seperti di Laravel, bukan
  menghabiskan jatah percobaan.
- `Duration? get debounceFor` hanya menjalankan dispatch terakhir dari satu burst
  dengan `debounceId` yang sama, selama itu setelahnya. Tanpa `debounceId` (nilai
  default) semua dispatch class itu adalah satu burst, apa pun isinya, seperti di
  Laravel: job tentang satu pelanggan menyebut pelanggan itu di sana. `debounceMaxWait` meloloskan
  burst yang panjang: dispatch pertama setelah waktu itu tidak menunggu. Dispatch
  itu tetap harus diambil worker sebelum digantikan dispatch berikutnya. Jadi bila
  jarak antar-dispatch lebih pendek daripada waktu tunggu job akan worker (antrean
  menumpuk, atau jeda 3 detik worker menganggur di MySQL, `--sleep`), burst bisa
  berjalan lebih lambat dari waktu itu, atau baru setelah burst berakhir. Job tidak
  bisa debounced sekaligus unique. Dispatch yang
  sudah digantikan oleh yang lebih baru tidak berjalan setelahnya, berapa pun
  delay-nya sendiri, dan tidak dicoba lagi: cache store mengingat yang terbaru
  sampai satu jam (atau sepuluh kali `debounceFor`, bila itu lebih lama) setelah
  dispatch lama yang terakhir jatuh tempo. Bila store kehilangan catatan itu, atau
  queue berhenti lebih lama dari itu, dispatch lama ikut berjalan: job yang
  di-debounce harus aman dijalankan dua kali. Selama store itu mati, job-nya
  menunggu di antara percobaan seperti job `WithoutOverlapping`, dan job pada
  percobaan terakhirnya dijalankan, sudah digantikan atau belum: dengan
  `tries: 1`, nilai default, itu berarti langsung.
  Di MariaDB 11.6 atau lebih baru, dengan lock di tabel `cache`, dispatch
  debounced yang tidak menunggu commit (`beforeCommit()`,
  `QUEUE_AFTER_COMMIT=false`) bisa membatalkan transaction tempat ia berada:
  bila transaction itu sudah membaca sesuatu, dan job yang sama di-dispatch di
  tempat lain sejak itu, server menolak dengan error 1020. Biarkan dispatch
  menunggu commit seperti bawaannya, beri transaction itu `attempts:`, atau
  taruh lock-nya di Redis (`QUEUE_UNIQUE_LOCK_STORE`).

### Memangkas job gagal dan batch
<!-- sha256:3a9d378141a4 -->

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
<!-- sha256:9d164b44edba -->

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
- Isolate yang Anda mulai dan akhiri sendiri (`Isolate.spawn`, `Isolate.kill`)
  tidak boleh sedang menjalankan `Directory.list()` saat diakhiri: di Linux dan
  macOS, Dart sebelum 3.15 bisa membuat seluruh proses crash.
  `listDirectory(directory)` memberi stream yang sama tanpa bahaya itu, dan
  `listSync()` juga aman. Di isolate yang dimulai Daravel (worker server, antrean,
  Horizon, dan pool ini), `Directory.list()` sudah aman apa adanya, kecuali untuk
  `Directory` yang dibuat di tempat lain lalu dikirim ke sana (kirim path-nya,
  dan buat objeknya di dalam task), untuk yang berasal dari
  `Directory.fromRawPath`, dan di tempat aplikasi memasang `IOOverrides` sendiri:
  `listDirectory` juga aman di sana.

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
<!-- sha256:23b4a79128d5 -->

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
<!-- sha256:67191fb1a165 -->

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

`addMany`, `addIf`, `push(key, [values])`, `has`, `forget`, dan `all()`
melengkapinya, bersama `getHidden`, `hasHidden`, `forgetHidden`, dan
`allHidden`. Setiap request dimulai kosong. Nilainya
harus bisa di-encode ke JSON, seperti data job, dan nilai tersembunyi
disimpan di payload job (tabel `jobs`), jadi jangan taruh secret sungguhan
di sana.

Request, job yang di-queue, tugas terjadwal, dan command masing-masing
punya context sendiri. Kode di luarnya (saat boot, tugas `runDetached`,
timer yang dimulai saat boot) berbagi satu context untuk isolate itu:
context ini tidak pernah dikosongkan, entri yang terlihat masuk ke setiap
catatan log yang dibuat di luarnya, dan ikut terbawa oleh setiap job yang
di-dispatch dari sana. Tambahkan ke dalamnya hanya hal yang menggambarkan
seluruh proses, dan `forget` key yang Anda tambahkan untuk satu pekerjaan:
loop yang menambahkan key baru setiap kali membuatnya terus membesar
selama isolate hidup. Listener event sebuah job (`JobProcessing`,
`JobProcessed`) berbagi context milik worker: yang mereka tambahkan ada
sampai job itu selesai, lalu context kembali seperti saat worker mulai,
seperti worker Laravel yang mengosongkan miliknya di antara job. Bila Anda
menjalankan dua `QueueWorker` sendiri, beri masing-masing satu scope
(`app.run(() => worker.run(…))`): dalam satu scope keduanya berbagi context itu,
dan job yang lebih dulu selesai mengosongkannya untuk keduanya. Scheduler
melakukan hal yang sama seperti worker setiap menit untuk kondisi tugasnya
(`when`).

## Penjadwalan
<!-- sha256:868a9a7621d7 -->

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

`schedule:work` dan scheduler embedded mulai dari menit yang sedang berjalan,
sehingga restart yang lama tidak menghilangkan satu menit pun (`schedule:work`
di Laravel menunggu menit penuh berikutnya). Setiap task pada menit itu
dicatat saat dimulai, dan scheduler yang dijalankan di mesin yang sama dalam
menit tersebut, setelah scheduler lama atau di sampingnya, hanya menjalankan
task yang belum dimulai; scheduler lama, selama masih bekerja, melewati task
yang sudah dimulai scheduler baru. Task yang sudah dimulai tidak dijalankan
lagi, juga bila terpotong di tengah jalan, dan scheduler baru tidak menunggu
task yang masih berjalan di scheduler lama: task yang membutuhkan hasil task
sebelumnya harus memeriksanya sendiri. Catatannya ada di cache store default,
jadi store itu harus tetap ada setelah proses berakhir (`file`, `database`,
atau `redis`); mesin yang memakainya bersama harus memiliki nama host yang
berbeda. Catatan itu disimpan satu hari, atau dua menit di store milik satu
proses. Bila sebuah task tidak dapat dikenali, task itu dijalankan lagi
daripada tidak sama sekali: store yang sedang mati, container baru (nama
host-nya lain), closure tanpa nama (beri nama dengan `named()`), scheduler
lama yang tertahan task lambat lebih dari satu hari. `onOneServer()` menjaga
task tetap satu kali dalam semua keadaan ini.

Saat `SIGTERM`, `schedule:work`, `schedule:run`, dan scheduler embedded tidak
memulai task baru dan menunggu task yang sedang berjalan, termasuk yang di
background, paling lama 30 detik sejak sinyal (`Scheduler.stop(drain:)`;
scheduler embedded memakai tiga perempat dari sisa shutdown timeout). Lock
`withoutOverlapping` dari task yang masih berjalan setelah itu dilepas dan
task tersebut berakhir bersama prosesnya, alih-alih menghalangi run berikutnya
sampai lock-nya kedaluwarsa; `dartisan schedule:clear-cache` melepas lock
overlap yang tertinggal dari scheduler yang di-kill. Task yang filter-nya
(`when`, `skip`) atau lock-nya melempar exception dicatat ke log dan dilewati
(`ScheduledTaskSkipped` dengan alasan `error`), dan task lain di menit itu
tetap berjalan; begitu juga task yang store lock-nya tidak menjawab dalam 30
detik, dan task yang berjalan beberapa kali dalam satu menit mencoba lagi pada
waktu berikutnya. Event listener yang melempar exception dicatat ke log, dan
task-nya tetap berjalan. Seperti di Laravel, lock `onOneServer` memakai
ekspresi dan nama task serta menit saat run dimulai, sehingga task lambat
sebelumnya tidak bisa menggesernya ke menit berikutnya di satu server. Lock
itu disimpan 23 jam sejak menit tersebut (di Laravel satu jam), jadi server
yang baru sampai ke task itu berjam-jam kemudian tidak menjalankannya lagi.
Server yang terlambat lebih dari 23 jam melewatkan task itu dan mencatatnya di
log, sebab tidak ada lagi yang memberi tahu apakah server lain sudah
menjalankannya. Job tanpa nama dari class yang sama dibedakan lewat datanya,
dan closure tanpa nama membutuhkan `named(...)`.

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

Seperti di cron dan Laravel, task yang membatasi tanggal dan juga hari dalam
minggu berjalan pada setiap hari yang cocok dengan salah satunya:
`monthlyOn(31).weekdays()` berjalan pada setiap hari kerja dan pada tanggal 31.
Pakai `when(...)` untuk hari yang harus cocok dengan keduanya.

Pengecualiannya adalah field ekspresi mentah yang diawali `*`: seperti di cron
sendiri, harinya harus cocok dengan keduanya. `cronExpression('0 0 */2 * 1')`
berjalan pada hari Senin yang bertanggal ganjil, sedangkan Laravel
menjalankannya pada setiap tanggal ganjil dan setiap hari Senin. Tulis `1-31/2`
sebagai ganti `*/2` untuk hari-hari seperti di Laravel.

Setiap frekuensi scheduler Laravel punya method-nya, dengan default Laravel:
`twiceMonthly(1, 16, '13:00')`, `daysOfMonth([1, 10, 20])`,
`quarterlyOn(4, '14:00')`, `yearlyOn(6, 1, '17:00')`, `everyOddHour()`,
`days([DateTime.monday, DateTime.thursday])`, dan seterusnya.
`lastDayOfMonth('23:30')` mengisi hari `L` pada ekspresi cron, yang dicari di
setiap bulan: Laravel menulis tanggal terakhir bulan berjalan ke dalam
ekspresinya, dan di sana itu benar karena setiap menit jadwalnya
dideklarasikan ulang.

Selama aplikasi dalam mode maintenance (`dartisan down`), task yang jatuh tempo
dilewati; tambahkan `evenInMaintenanceMode()` pada task yang harus tetap
berjalan ([Mode maintenance](deployment.md#mode-maintenance)):

```dart
schedule.command('db:backup').hourly().evenInMaintenanceMode();
```

### Task sub-menit
<!-- sha256:a6c0b13bb4b3 -->

Seperti di Laravel 10.x ke atas, sebuah task bisa berjalan lebih dari sekali
per menit: `everySecond()`, `everyTwoSeconds()`, `everyFiveSeconds()`,
`everyTenSeconds()`, `everyFifteenSeconds()`, `everyTwentySeconds()`, dan
`everyThirtySeconds()`, atau `everySeconds(n)` untuk `n` lain yang merupakan
pembagi positif 60 di bawah 60 (selain itu `ArgumentError`).

```dart
schedule.job(const CollectResults()).everyTenSeconds().withoutOverlapping();
schedule.call(drain).everySeconds(12).named('drain');
```

Task itu jatuh tempo setiap menit (constraint yang di-set sesudahnya, seperti
`weekdays()`, mempersempit menitnya), dan run menit itu mengulanginya pada
detik kelipatan intervalnya (0, 10, 20, ... untuk `everyTenSeconds()`)
sampai tick terakhirnya di menit itu: `schedule:run` yang dijalankan cron
bertahan sampai tick itu selesai (run `everyThirtySeconds()` yang mulai di
:00 berakhir setelah tick :30-nya, run `everySecond()` bersama menitnya),
dan `schedule:work` serta `serve --embed-scheduler` berbuat sama setiap
menit. Tick mengikuti jam scheduler: sebuah run mengambil tick hanya selama
jam berada di menit run itu, sehingga run yang tertahan melewati menitnya
menyerahkan menit berikutnya ke run berikutnya, dan tick yang filter atau
lock-nya baru menjawab setelah menitnya berakhir tidak dimulai
(`ScheduledTaskSkipped` dengan alasan `late`). Run yang mulai terlambat
langsung mengambil tick saat itu. Filter diperiksa di setiap
tick. Task menitan berjalan seperti sebelumnya, dan aplikasi tanpa task
sub-menit tetap bangun sekali per menit. `schedule:list` menampilkan
interval di belakang ekspresinya (`* * * * * 10s`) dan tick berikutnya, dan
`schedule:run` mencetak setiap hasil begitu ada, beserta waktunya (task
background sebagai `RUNNING IN BACKGROUND` saat dikirim).

Tick yang mendapati run sebelumnya dari task itu masih berjalan di scheduler
yang sama dilewati (`ScheduledTaskSkipped` dengan alasan `overlap`), tidak
pernah diantrekan: run 25 detik dari task `everyTenSeconds()` melewati tick
detik 10 dan 20 dan berjalan lagi di detik 30. Bila jam melewati beberapa
tick sekaligus (jeda panjang), setiap tick yang lebih awal dilewati sekali
(`overlap`, atau `missed` bila task sedang tidak berjalan) dan hanya yang
terakhir yang bisa berjalan; bila jam melewati akhir menit, tick yang
tersisa di menit itu dilewati dengan cara yang sama.

Antarproses dan antarserver, dua hal penting. `withoutOverlapping()` dan
`onOneServer()` mengambil lock-nya di store `QUEUE_UNIQUE_LOCK_STORE`, yang
harus dipakai bersama (`database` atau `redis`): dengan queue sync,
defaultnya `process`, salinan di setiap proses, sehingga dua proses
`schedule:run` yang dijalankan cron tidak melihat lock satu sama lain. Dan
`withoutOverlapping()` memisahkan run sebuah task, dengan lock-nya diambil
untuk setiap tick, hanya selama lock itu berlaku (`expiresAfter`, defaultnya
24 jam): run yang lebih lama dari itu bisa bertemu run berikutnya. Ia tidak
membuat sebuah tick berjalan sekali di semua server (setiap server
menjalankannya bila lock-nya bebas); `onOneServer()` yang melakukannya:
server yang mendapat lock menit itu menjalankan semua tick menit itu dan
server lain berhenti mencoba sampai menit berikutnya, seperti di Laravel
(satu lock per menit, bukan per tick). Dengan keduanya, menit ditentukan
lebih dulu, sehingga server yang tidak memilikinya tidak pernah
memperebutkan lock overlap.

`SIGTERM` langsung menghentikan pengulangan, tanpa menunggu tick berikutnya,
di bawah `schedule:work`, `serve`, dan kini `schedule:run` juga. Sejak
sinyal itu, tick yang sedang berjalan, task background, dan apa pun yang
masih ditunggu run itu sendiri (task foreground, filter, lock, cache)
mendapat drain: 30 detik di bawah `schedule:run` dan `schedule:work`, tiga
perempat dari sisa shutdown timeout di bawah scheduler embedded. Scheduler
yang sudah dihentikan tidak mengambil lock: tick yang filter-nya menjawab
setelah sinyal tidak mengklaim menit `onOneServer`, dan menit yang
terklaim saat sinyal datang dikembalikan agar server lain menjalankannya.
Bila drain menyerah, `schedule:run` dan `schedule:work` melepas lock
overlap task yang masih berjalan (paling lama 5 detik), memberi shutdown
aplikasi 10 detik, lalu mengakhiri prosesnya (`Scheduler.stop()`,
`Scheduler.finish()`, `Scheduler.abandonedTasks`). Tanpa sinyal,
`schedule:run` menunggu task background-nya sebelum mematikan aplikasi;
exit code-nya menunjukkan bagaimana task foreground berakhir dan apakah task
background berhasil dimulai, bukan bagaimana task background berakhir.

`dartisan schedule:interrupt` (milik Laravel, untuk deploy) membuat run yang
sedang berjalan tidak memulai tick lagi. Command ini menghitung interrupt di
cache store default (`CACHE_STORE`) dengan increment atomik milik store:
dua interrupt bersamaan sama-sama terhitung, tulisan yang terlambat tidak
pernah menutupi yang lebih baru, dan tidak ada jam yang dibandingkan,
sehingga server tidak perlu sepakat soal waktu. Sebuah run membaca hitungan
itu di samping tick pertamanya dan berhenti di tick berikutnya begitu
hitungannya bertambah; interrupt yang terhitung sebelum pembacaan pertama
itu tidak menghentikannya, sehingga scheduler yang mulai di tengah deploy
tetap berjalan. Di store yang belum punya hitungan, run menulis hitungan
nol, sehingga interrupt pertama menambahnya. Pengirimannya best effort: run
yang tidak bisa membaca store tetap berjalan (error-nya dicatat ke log).
Store Redis membaca koneksi yang putus sebagai miss dan gagal menulis nol,
jadi run yang pembacaan pertamanya gagal memakai hitungan berikutnya yang
terbaca sebagai titik awalnya, alih-alih menganggap interrupt lama sebagai
interrupt baru; interrupt yang terhitung selagi run tidak bisa membaca
terlewat. Mengosongkan store selagi ada run berjalan menghilangkan
interrupt yang seharusnya mereka lihat. Store-nya harus bisa dibaca
scheduler dari proses lain: store cluster (`database`, `redis`) atau `file`
di satu mesin; command ini menolak store di memori proses, apa pun namanya.
Deploy me-restart `schedule:work` dan `serve` seperti biasa;
`schedule:interrupt` ditujukan untuk `schedule:run` dari cron, yang kalau
tidak akan mengulang kode lama sampai menit berakhir.

Perbedaan Daravel dari Laravel: setiap task sub-menit menjaga iramanya
sendiri di samping task lain (Laravel menjalankan event satu menit satu per
satu, sehingga yang lambat menunda sisanya); tick jatuh pada detik tetap
dalam menit, sedangkan Laravel menghitung interval dari pemeriksaan
sebelumnya, sehingga ia menjalankan ulang task yang lambat begitu run-nya
selesai; tick yang mendapati task masih berjalan di scheduler yang sama
dilewati walau tanpa `withoutOverlapping()`; `schedule:run` Laravel
menghapus interrupt saat mulai, milik Daravel membandingkan hitungannya
dengan yang ia baca; dan `everySeconds(n)` bersifat public (`repeatEvery()`
di Laravel protected).

Command terjadwal (`schedule.command(...)`) berjalan berdampingan bila tick
atau menitnya bertumpuk. Setiap run punya objek command dan aplikasinya
sendiri, dan aplikasi yang dimatikan membiarkan compute worker
(`Concurrency.run`) milik yang lain tetap berjalan: worker berhenti bersama
aplikasi terakhir di isolate itu. Namun output proses dipakai bersama: dua
run sekaligus menyelang-nyelingkan barisnya (judul yang satu di antara
baris yang lain), dan spinner bisa menimpa baris run lain. Command yang
ditambahkan ke runner setelah runner dibuat (`addCommand`) tidak bisa
dibuat ulang: run-nya bergiliran di runner itu. Berikan sebagai factory
(`DartisanRunner(createApp, commands: [ReportsCommand.new])`) agar run-nya
bisa bertumpuk.

Jalankan `queue:work` sebagai proses tersendiri bila job-nya bisa timeout. Dart
tidak bisa menghentikan handler yang melewati timeout-nya; yang mengakhirinya
hanya berakhirnya proses atau isolate tempat ia berjalan, dan worker terjadwal
berbagi tempat itu dengan scheduler. Bila worker itu harus me-release job
seperti itu, scheduler ikut berakhir, supaya percobaan berikutnya tidak
berjalan di samping yang pertama:

- Task lain di menit yang sedang berjalan tetap dijalankan, sampai 30 detik
  setelah menit itu. Tidak ada menit baru yang dimulai, dan tidak ada worker
  terjadwal yang mengambil job lagi.
- Setelah itu `schedule:work` berakhir dengan exit code 1, agar process
  manager-nya menjalankannya lagi, begitu juga `schedule:run`, segera setelah
  semua task-nya selesai. Scheduler tertanam (`serve --embed-scheduler`)
  dijalankan lagi oleh server, yang tetap melayani.
- Job itu menunggu dua menit sebelum percobaan berikutnya, atau selama
  backoff-nya bila itu lebih lama. Saat itu handler pertama sudah berakhir,
  jadi worker di proses lain pun tidak berjalan di sampingnya. Waktu tunggu itu
  ikut dihitung dalam `retryUntil`: job yang `retryUntil`-nya lewat selama
  menunggu gagal dengan `MaxAttemptsExceededException` tanpa percobaan lagi.
  Sisakan lebih dari dua menit setelah timeout di sana, atau pakai `tries`.

Satu peringatan di log menjelaskan hal ini. Task yang berjalan lebih lama dari
30 detik itu dipotong, seperti pada `SIGTERM`. Bila queue tidak menerima job itu
kembali (penyimpanannya mati), tidak ada yang menahannya selama dua menit:
scheduler langsung berakhir, termasuk yang tertanam, dan peringatan kedua
menjelaskannya. Task yang sedang berjalan dipotong, dan scheduler yang
dijalankan lagi di menit yang sama mengulang task menit itu bila ia tidak bisa
membaca task mana yang sudah dimulai.

Di test, bekukan jam: dengan `Clock.fake(...)` dan tanpa `clock:` yang
diberikan ke `Scheduler`, `run()` memajukan waktu beku dari tick ke tick
alih-alih tidur, sehingga satu menit penuh berjalan sekaligus. Tick
foreground tidak memakan waktu beku (run menunggunya), dan task yang
memajukan jamnya sendiri (`Clock.travel(25.seconds)`) memerankan run yang
lambat; tick background berjalan di samping jam beku dan melewati tick yang
datang selagi ia masih berjalan. Task foreground tidak boleh menunggu tick
berikutnya dari task lain: waktu beku baru maju setelah tick foreground
selesai, sehingga penantian itu tidak pernah berakhir. Jadikan task yang
menunggu itu `runInBackground()`.

## Padanan Laravel
<!-- sha256:c96434222283 -->

Bagian lain dari Laravel yang ikut didukung, beserta API yang bisa dicari di pub.dev.

| Laravel | Daravel | API | Catatan |
| :-- | :-- | :-- | :-- |
| `Cache::flexible($key, [$fresh, $stale], fn)` | `await Cache.flexible(...)` | `Cache.flexible` |  |
| `SendEmail::dispatch()->withoutDelay()` | `.withoutDelay()` | `PendingDispatch.withoutDelay` |  |
| `public $deleteWhenMissingModels = true` | `bool get deleteWhenMissingModels => true` | `Job.deleteWhenMissingModels` |  |
| `#[DebounceFor(60)]` | `Duration? get debounceFor => ...` | `Job.debounceFor` |  |
| `(new WithoutOverlapping($key))->shared()` | `WithoutOverlapping(key, shared: true)` | `WithoutOverlapping.shared` |  |
| `->everyTenSeconds() / everySecond()` | `.everyTenSeconds() / .everySecond()` | `ScheduledTask.everySeconds` | Tick pada detik tetap dalam menit; tick yang masih berjalan dilewati. |
| `php artisan schedule:interrupt` | `dartisan schedule:interrupt` | `Scheduler.interrupt` | Butuh `CACHE_STORE` yang dipakai bersama oleh scheduler. |
