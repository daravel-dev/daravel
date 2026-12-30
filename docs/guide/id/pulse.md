<!-- source: pulse.md -->
<!-- sha256:faf723c41c8a -->
# Pulse

`daravel_pulse` menyajikan sebuah dashboard, dari aplikasi Anda, tentang apa
yang sedang dikerjakannya: berapa banyak request yang dijawab dan seberapa
cepat, route mana yang lambat, query mana yang lambat, exception apa yang
dilempar, seberapa panjang queue, dan job mana yang gagal. Paket ini
mengikuti Laravel Pulse, tanpa database sendiri atau layanan eksternal:
setiap worker isolate mencatat di memori, dan halaman menggabungkannya.

```bash
dartisan pub:add pulse
```

`pub:add` menambahkan dependency, pemanggilan `.withPulse()` di bawah (tanpa
middleware: tambahkan sebelum halaman ini dipakai di luar local) dan
pengaturan `PULSE_*` ke `.env.example`. Dengan `dart pub add daravel_pulse`,
Anda mendaftarkannya sendiri:

```dart
// bootstrap/app.dart
import 'package:daravel_pulse/daravel_pulse.dart';

Application createApp() => Application.configure(basePath: basePath)
    .withPulse()
    // ...
    .create();
```

Dashboard ada di `/pulse` (`PULSE_PATH`, atau `withPulse(path:
'/admin/pulse')`). Halaman ini diperbarui setiap lima detik dan menampilkan
1 jam, 6 jam, atau 24 jam terakhir.

## Siapa yang boleh melihat
<!-- sha256:17d8d67b5e31 -->

Seperti di Laravel Pulse, dashboard hanya terbuka di `APP_ENV=local`. Di
tempat lain (termasuk `testing`), gate `viewPulse` yang memutuskan, untuk
user yang login lewat session:

```dart
// bootstrap/policies.dart
gate.define('viewPulse', (user, _) => user is User && user.isAdmin);
```

Tanpa session, `Pulse.auth` memutuskan per request. Ini tambahan Daravel,
karena Laravel Pulse hanya punya gate. Nilainya disimpan per isolate, jadi
panggil di dalam `createApp`, yang dijalankan setiap worker isolate:

```dart
Pulse.auth(
  (request) => constantTimeEquals(request.header('x-pulse-key') ?? '', key),
);
```

Middleware tidak pernah membuka dashboard: `withPulse(middleware: [...])`
hanya berjalan sebelum keputusan itu. Tanpa parameter ini, dashboard berada
di belakang group `web` bila aplikasi punya session, dan tanpa middleware
bila tidak.

`PULSE_ENABLED=false` tidak mencatat apa pun dan menjawab 404.

Halaman ini punya Content-Security-Policy sendiri, dengan nonce baru untuk
style dan script inline-nya. Bila htmx menukarnya ke halaman tempat sebuah
link berada, style-nya, yang ada di head, hilang (htmx 1.x dan 2.x hanya
mengambil body), dan di bawah policy halaman itu script-nya tidak berjalan:
tak satu kartu pun terisi. Karena itu request htmx untuk halaman ini
(`HX-Request: true`, yang dikirim link ber-`hx-boost`) dijawab `204` dengan
`HX-Redirect` ke URL yang sama, dan htmx memuat dashboard sebagai halaman
utuh: link ke sana tidak perlu `hx-boost="false"`. API-nya tidak berubah.

## Yang ditampilkan
<!-- sha256:25d3afac350a -->

- **Request.** Jumlah, server error (5xx), request lambat, dan waktu
  rata-rata, dengan grafik sepanjang periode. Polling dashboard sendiri
  tidak dihitung.
- **Request lambat.** Dikelompokkan per pola route (`/users/{id}`, bukan
  path mentah), dengan jumlah dan yang paling lambat.
- **Query lambat.** Dikelompokkan per SQL dan koneksi. Binding tidak pernah
  disimpan, jadi nilai di dalam `where` tidak sampai ke halaman.
- **Shadow parity drift.** Route yang jawabannya berbeda dari Laravel, dengan
  `withUpstream(shadowSampleRate:)`: path dan jenis perbedaannya, tidak pernah
  nilainya.
- **Exception.** Server error, dan apa pun yang dilempar job (setiap percobaan),
  dikelompokkan per class dan per frame pertama di kode Anda, dengan pesan dan
  stack trace terakhir. Response 4xx sebuah request (validasi, not found,
  forbidden) tidak dihitung sebagai exception di sini.
- **N+1 dan query storm.** Request, job, task terjadwal, atau scope yang Anda
  beri nama ([di bawah](#n1-di-job-task-dan-command)) yang menjalankan satu
  statement sebanyak `PULSE_N_PLUS_ONE_THRESHOLD` kali, atau total
  `PULSE_QUERY_STORM_THRESHOLD` query, beserta statement dan route atau
  namanya. Query cepat pun bisa menumpuk, jadi ambang query lambat tidak akan
  menangkapnya.
- **Tunggu koneksi.** Query yang menunggu koneksi bebas selama
  `PULSE_POOL_WAIT_THRESHOLD`, per koneksi. Artinya pool terlalu kecil, bukan
  database yang lambat. Transaksi dihitung sekali, saat mengambil koneksinya,
  dan SQLite tidak punya pool.
- **Queue dan job.** Job yang menunggu di setiap queue pada `PULSE_QUEUES`,
  baris `failed_jobs` dalam periode itu (dari semua proses worker, karena
  diambil dari tabel), dan job lambat atau gagal yang dijalankan isolate server
  ini. Di atas 500 job gagal kartunya menulis `500+`; store buatan sendiri yang
  bukan `FailedJobPages` dihitung seluruhnya.
- **Worker.** Setiap isolate, request yang sudah dijawabnya, request yang
  sedang berjalan, dan memori proses.
- **Reverb.** Saat ada client Pusher yang tersambung ([Broadcasting](broadcasting.md#memantau-server)),
  laporan terakhir setiap isolate per aplikasi: koneksi, subscription per
  tipe channel, pesan masuk dan keluar sejak laporan sebelumnya, dan p95
  fan-out. Disembunyikan bila tidak ada isolate yang melayani client Pusher.

### N+1 di job, task, dan command
<!-- sha256:bef5428898e8 -->

Kartu ini menampilkan request sebagai `GET /orders`, dan pekerjaan lain dengan
jenis dan namanya:

- `JOB`: sebuah job, di worker atau di driver `sync`, dengan nama yang sama
  seperti di job lambat. Setiap percobaan dihitung, juga yang gagal.
- `TASK`: sebuah task terjadwal, dengan namanya (`named`), termasuk command
  yang dijadwalkan.
- `SCOPE`: sebuah scope yang Anda buka dengan nama Anda sendiri.

Command itu sendiri tidak ditampilkan, karena bisa berjalan berminggu-minggu.
Beri nama setiap putaran loop-nya, maka putaran itulah yang ditampilkan:

```dart
while (true) {
  await app.run(() => importNewOrders(), scope: 'poll');
  await Future<void>.delayed(const Duration(seconds: 5));
}
```

Command atau `queue:work` adalah proses tersendiri: dashboard server hanya
menampilkan barisnya dengan `PULSE_STORAGE_DRIVER=database`
([di bawah](#semua-server-lintas-restart)). Secara default baris itu tinggal di
memori proses tersebut.

Beri nama putarannya, bukan loop-nya: scope yang terbuka lebih dari satu jam
tidak ditampilkan, dan query-nya dihitung untuk job, task, atau request di
sekelilingnya, bila ada. Query yang dijalankan queue worker atau scheduler itu
sendiri juga tidak ditampilkan. Tanpa scope bernama (`app.run` saja berarti `command`),
tidak ada yang dihitung.

Sebuah query dihitung untuk yang paling dalam. Job `sync` atau scope bernama di
dalam request yang melewati ambang ditampilkan tersendiri, dan query-nya tidak
dihitung untuk request itu; query dari yang di bawah ambang tetap dihitung,
bila ia selesai sebelum request itu.
Request dan pekerjaan lain masing-masing punya sepuluh tempat di kartu, jadi
batch besar tidak menutupi sebuah halaman.

Tidak setiap pengulangan adalah N+1. Job yang membaca tabel halaman demi
halaman, menulis dalam batch, atau mengirim banyak job memang sering
menjalankan satu statement, dan juga ditampilkan. Lihat statement-nya:
pencarian satu baris (`WHERE id = ?`) adalah yang sebaiknya dimuat sekaligus
untuk semua baris. Bila job memang dirancang begitu, isi
`PULSE_WORK_QUERY_THRESHOLD`: mulai dari jumlah query ini sebuah job, task, atau
scope ditampilkan, menggantikan kedua ambang tadi, yang tetap berlaku untuk
request.

## Pengaturan
<!-- sha256:22f851e86508 -->

| Key | Default | Arti |
|---|---|---|
| `PULSE_ENABLED` | `true` | `false`: tidak ada yang dicatat, 404 |
| `PULSE_PATH` | `/pulse` | Path dashboard |
| `PULSE_SLOW_REQUESTS_THRESHOLD` | `1000` | Milidetik mulai sebuah request dicatat |
| `PULSE_SLOW_QUERIES_THRESHOLD` | `1000` | Milidetik mulai sebuah query dicatat |
| `PULSE_N_PLUS_ONE_THRESHOLD` | `5` | Jumlah pengulangan satu statement dalam satu request, job, task terjadwal, atau scope bernama yang dicatat |
| `PULSE_QUERY_STORM_THRESHOLD` | `25` | Jumlah query dalam salah satunya yang dicatat, apa pun isinya |
| `PULSE_WORK_QUERY_THRESHOLD` | kedua ambang di atas | Jumlah query mulai dari mana sebuah job, task terjadwal, atau scope bernama dicatat, menggantikan kedua ambang di atas; khusus Daravel |
| `PULSE_POOL_WAIT_THRESHOLD` | `20` | Milidetik menunggu koneksi yang dicatat |
| `PULSE_PARITY_DRIFT_THRESHOLD` | `5` | Jumlah drift satu route dalam periode, mulai dari mana kartu Shadow parity drift menandainya; khusus Daravel |
| `PULSE_SLOW_JOBS_THRESHOLD` | `1000` | Milidetik mulai sebuah job dicatat |
| `PULSE_QUEUES` | `default` | Queue di koneksi default yang ukurannya ditampilkan |
| `PULSE_PUBLISH_SECONDS` | `5` | Seberapa sering worker mengirim laporannya, di bawah supervisor, atau menulis ke storage database |
| `PULSE_STORAGE_DRIVER` | `process` | `database`: setiap server menulis ke tabel `CreatePulseTables` (lihat di bawah) |
| `PULSE_DB_CONNECTION` | koneksi default | Koneksi untuk storage `database`, dan untuk `CreatePulseTables` |
| `PULSE_STORAGE_ALLOW_SQLITE` | `false` | `true` mengizinkan storage `database` memakai SQLite (satu server, test) |

Key threshold sama dengan Laravel Pulse, jadi satu `.env` melayani keduanya.

## Cara kerjanya
<!-- sha256:df7acddddbe6 -->

Setiap isolate menyimpan sebuah `PulseRecorder`: jumlah request per menit,
serta request lambat, query lambat, exception, dan job dalam bucket sepuluh
menit, dikelompokkan (paling banyak 50 kelompok per jenis per bucket),
selama 24 jam. Pemakaian memori tetap terbatas, seberapa pun sibuknya
server, begitu juga ukuran kiriman setiap worker. Lima puluh yang pertama
menempati tempatnya, dan belum tentu itu yang paling lambat: kartu menyebutkan
berapa banyak lagi yang ada.

Dengan `APP_ISOLATES` di atas 1, isolate yang mencatat sesuatu mengirimnya ke
coordinator beberapa detik kemudian (`PULSE_PUBLISH_SECONDS`): hanya sepuluh
menit tempat ia mencatat, bukan seluruh hari. Isolate yang menjawab dashboard
menggabungkan kiriman setiap worker, untuk periode yang ditampilkan, dengan
laporannya sendiri. Worker yang crash membawa laporannya
pergi. Worker tertanam ([deployment](deployment.md#satu-proses-queue-dan-scheduler-tertanam)) mengirim laporannya
dengan cara yang sama, juga di samping server dengan satu isolate. Secara default data hidup di dalam proses: restart dimulai dari nol,
dan dua server di belakang load balancer masing-masing menampilkan datanya
sendiri.

### Semua server, lintas restart
<!-- sha256:ab65016e522e -->

Dengan `PULSE_STORAGE_DRIVER=database` data disimpan di database, sehingga
dashboard server mana pun menampilkan semua server dan restart tetap
menyimpan riwayat hari itu. Daftarkan migration tabelnya:

```dart
.withPulse()
.withMigrations([...migrations, const CreatePulseTables()])
```

```dotenv
PULSE_STORAGE_DRIVER=database
# PULSE_DB_CONNECTION=pulse   (koneksi lain; selain itu koneksi default)
```

Storage-nya adalah server database: PostgreSQL, MySQL, atau MariaDB.
SQLite ditolak saat boot, karena tulisan yang menunggu lock-nya memblokir
isolate beserta request-nya; `PULSE_STORAGE_ALLOW_SQLITE=true` mengizinkannya
untuk satu server atau test. `CreatePulseTables` membuat tabel di
`PULSE_DB_CONNECTION` (atau di `CreatePulseTables(connection: ...)`),
hanya yang belum ada: dengan Pulse di koneksi tersendiri, `migrate:fresh`
mengosongkan koneksi default dan menjalankannya lagi tanpa error, dan
rollback hanya menghapus tabel di sana yang kosong: tabel yang berisi baris
dibiarkan, dan log menyebut statement yang menghapusnya. Kolom
`instance` memuat 160 karakter, sehingga index-nya muat dalam key 768 byte
InnoDB dengan page 4 KB.

Setiap isolate di setiap server menulis apa yang dicatatnya beberapa detik
setelah mencatat sesuatu (`PULSE_PUBLISH_SECONDS`, satu transaksi, tidak ada
saat menganggur), sebelum dashboard-nya membaca, dan sekali lagi saat
aplikasi berhenti (menunggu paling lama lima detik, lalu mencatat di log
apa yang hilang). Satu isolate menjalankan satu tulisan dalam satu waktu.
Isolate hanya menulis baris miliknya sendiri (menit dan bucket sepuluh
menitnya, masing-masing utuh), sehingga server tidak pernah saling
menunggu; setiap tulisan bernomor, jadi tulisan yang diambil lebih awal
tetapi datang terlambat tidak mengubah apa pun, apa pun yang dilakukan jam,
dan datanya ikut di tulisan berikutnya. Server yang mati membawa apa yang
dicatatnya sejak tulisan terakhirnya, paling lama beberapa detik. Tulisan
tidak pernah menjadi bagian dari transaksi aplikasi: tulisan yang diminta
request dashboard di dalam transaksi berjalan di koneksinya sendiri.
Bila dipanggil langsung di dalam transaksi seperti itu, atau di dalam
transaksi di koneksi lain yang sendirinya berjalan di dalam transaksi di
koneksi storage, `store` milik storage database tidak menulis apa pun dan
menjawab `false` alih-alih menjadi bagian transaksi itu, yang rollback-nya
akan menghilangkan datanya;
tulisan berikutnya membawa datanya. Bacaan dashboard yang memakai koneksi
transaksi itu (storage database, storage apa pun yang di-bind aplikasi,
ukuran antrean database dan job yang gagal) menjadi savepoint transaksi
itu, sehingga bacaan yang gagal (tabelnya belum dibuat) tidak
mengakhirinya di PostgreSQL. Bacaan itu tidak diputus setelah lima detik:
ia menunggu seperti query aplikasi sendiri, sehingga savepoint-nya sudah
selesai sebelum dashboard menjawab. Di MySQL dan MariaDB, batas waktu
klien driver juga mati di dalam transaksi, sehingga bacaan seperti itu
tidak punya batas waktu selain lock wait timeout server. Bacaan yang
tidak memakai koneksi seperti itu (antrean Redis, memory, atau sync, job
gagal yang disimpan di memory, storage database di koneksi lain) tetap
mendapat lima detik. Driver antrean milik aplikasi (`QueueManager.extend`)
dibaca sebagai driver yang mungkin memakai koneksi transaksi itu, kecuali
ia mengimplementasikan `NonDatabaseQueueDriver`. Pulse me-resolve driver
sekali setiap kali membaca ukuran antrean. Jika factory melempar exception,
ukuran antrean tidak diketahui. Untuk storage database, antrean database,
dan job gagal yang tersimpan di database, Pulse memeriksa transaksi pada
`DatabaseManager` dan koneksi milik masing-masing implementasi. Storage,
antrean, atau penyimpan job gagal milik aplikasi dianggap mungkin memakai
transaksi mana pun yang terbuka, apa pun `DatabaseManager`-nya. Jadi bacaannya
di dalam transaksi tidak punya batas waktu, dan bacaan yang menunggu commit
transaksi itu menunggu selamanya.

Jika bacaan mengakhiri transaksi (deadlock di MySQL atau lock wait timeout
dengan `innodb_rollback_on_timeout`), Pulse melempar
`PulseTransactionEndedException` sekalipun pembungkus storage menelan
error tersebut. Hal yang sama berlaku saat PostgreSQL menolak savepoint
karena statement sebelumnya sudah membatalkan transaksi. Pulse memeriksa
`transactionUsableOn` tanpa menjalankan query yang terlihat oleh listener.
Exception ini menyebutkan koneksi yang terdampak dalam `connections` dan
menyimpan error bacaan atau savepoint dalam `cause`. Biarkan exception
mencapai `DB.transaction(attempts: n)` agar transaksi dapat diulang saat
terjadi deadlock. Jika Anda menangkapnya lalu kembali secara normal,
level yang terdampak tetap gagal dan callback `afterCommit`-nya tidak
pernah berjalan.

Apa yang
ditinggalkan atau gagal disimpan sebuah tulisan dicoba lagi oleh timer-nya
beberapa detik kemudian, walau tidak ada catatan baru. Di MySQL, tulisan
pertama banyak server sekaligus menyisipkan tanpa mengunci gap, dan
tulisan yang tetap terkena deadlock dicoba lagi (lima percobaan). Tidak
ada yang ditulis setelah aplikasi berhenti: tulisan yang masih menunggu di
belakang tulisan yang lambat saat lima detik penghentian habis tidak
pernah dimulai. Grup yang terlalu panjang untuk kolom `TEXT` (65.535 byte)
dipendekkan teksnya. Grup dikunci dengan digest SHA-256 dari kesamaannya
(misalnya SQL utuh), sehingga teks yang ditampilkan bisa dipotong (SQL
pada 1.000 karakter) tanpa menggabungkan dua grup atau memecah satu grup.
Dashboard menunggu tulisan isolate-nya paling lama dua detik, lalu membaca
apa yang tersimpan (paling lama lima detik di luar transaksi di koneksi
storage, seperti di atas, bila tidak ia menampilkan server-nya sendiri), paling banyak 5.000 entri per kartu, yaitu entri
bucket terbaru: lebih dari itu, kartu meninggalkan yang paling lama. Satu
query membaca entri semua kartu, jadi memuat halaman biasanya berarti lima query
untuk rentang mana pun. Ukuran queue dan job yang gagal menambahnya bila
keduanya ada di database, begitu juga penulisan apa yang baru dicatat isolate
ini dan, sekali semenit, penghapusan baris lama. Baris
yang lebih tua dari sehari dihapus di luar tulisan, beberapa ratus
sekaligus, oleh satu isolate di cluster dalam satu waktu, yang berhenti
bila isolate lain mengambil alih lease-nya atau lease-nya habis. Setiap
penghapusan memeriksa lagi, di dalam statement-nya, bahwa barisnya masih
lama dan lease-nya masih dipegang: server yang menulis sementara itu tetap
memiliki barisnya, dan isolate yang tertahan melewati lease-nya tidak
menghapus apa pun. Setiap isolate dinamai
menurut server-nya: nama host, lalu isolate (`web-1/daravel-worker-2`, nama
yang sangat panjang dipendekkan dengan hash); kartu Workers dan memorinya
adalah milik yang menulis dalam dua menit terakhir, dan catatan yang lain
tetap dihitung.
Dashboard menoleransi selisih jam satu menit antar server. Query dan
transaksi Pulse sendiri tidak dicatat sebagai milik aplikasi. Tanpa
tabelnya, log meminta Anda menjalankan `CreatePulseTables`, dan dashboard
menampilkan server tempat ia berjalan. `PulseStorage` buatan sendiri yang
di-bind dengan `withBindings` menggantikan storage database.

Tabelnya adalah `daravel_pulse_workers`, `daravel_pulse_minutes`,
`daravel_pulse_entries`, dan `daravel_pulse_leases` (siapa yang memangkas). Laravel Pulse menyimpan datanya di tabel `pulse_*`
dengan bentuk lain; namanya terpisah, jadi aplikasi Laravel yang berbagi
database tetap memakai dashboard-nya sendiri. `PULSE_INGEST_DRIVER=redis`
dan `pulse:work` dari Laravel tidak diperlukan di sini: setiap isolate
sudah mengumpulkan request-nya di memori dan menulisnya dalam satu batch
setiap beberapa detik, sedangkan Laravel menulis di setiap request. Untuk
metrik lebih dari sehari, ekspor `/metrics` ke Prometheus
([Operasional](operations.md)).
