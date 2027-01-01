<!-- source: deployment.md -->
<!-- sha256:419063ae4ba9 -->
# Deployment

## Konsep & Arsitektur Ahead-of-Time (AOT) Native Bundle
<!-- sha256:bc5c8c5f4f6d -->

Daravel dirancang dari fondasinya untuk memutus ketergantungan pada runtime interpreter yang berat seperti PHP-FPM atau Node.js. Melalui kompilasi **Ahead-of-Time (AOT)**, seluruh kode aplikasi, router, middleware, ORM Eloquent, dan dependensi dikompilasi menjadi kode mesin dan dikirim sebagai **satu bundle mandiri (sebuah folder), tanpa Dart SDK atau runtime di server**. Salin folder itu utuh, lalu jalankan `bin/server`:

```
 ┌────────────────────────────────────────────────────────────────────────────────────────┐
 │                        ALUR KOMPILASI AOT NATIVE BUNDLE DARAVEL                        │
 └────────────────────────────────────────────────────────────────────────────────────────┘
    Kode Sumber Proyek                  Tree-Shaking & AOT                   Hasil Akhir
  ┌─────────────────────┐              ┌────────────────────┐          ┌─────────────────────┐
  │ • routes/           │              │  dart build cli    │          │  build/server/bundle│
  │ • app/models/       │ ───────────▶ │  (dartisan build)  │ ───────▶ │  • bin/server       │
  │ • app/controllers/  │              │  Kompilasi Mesin   │          │  • lib/             │
  │ • kernel & packages │              │  Bebas Reflection  │          │ (satu folder, ~14MB)│
  └─────────────────────┘              └────────────────────┘          └─────────────────────┘
```

Isi folder itu bergantung pada sistem yang mem-build-nya. Di host Linux,
`dart build cli` membagi program menjadi dua:

| File | Isinya |
| :-- | :-- |
| `bin/server` | Launcher: runtime AOT dari Dart SDK |
| `lib/libdartaotserver.so` | Aplikasi yang sudah dikompilasi |
| `lib/libsqlite3.so` | SQLite, ditinggalkan oleh `build --no-sqlite` |

`build --with-cli` menambahkan `bin/dartisan` beserta program
terkompilasinya, `lib/libdartaotdartisan.so`, ke folder yang sama.

Di host macOS atau Windows, `bin/server` (`bin/server.exe` di Windows)
memuat runtime dan aplikasi yang sudah dikompilasi sekaligus, dan `lib/`
hanya berisi library native seperti SQLite. Begitu pula bundle Linux yang
di-cross-compile di salah satu sistem itu
([di bawah](#build-di-satu-os-jalankan-di-os-lain)). Dalam semua kasus,
file-file itu saling menemukan lewat letaknya di dalam folder, jadi salin
seluruh folder, jangan hanya `bin/server`. Untuk proyek baru
(`dartisan new`, template `api`), bundle Linux berukuran sekitar 14 MB:
5,5 MB launcher, 6,4 MB aplikasi yang sudah dikompilasi, 1,7 MB SQLite.

Di Linux, bundle membutuhkan glibc: 2.34 atau lebih baru untuk SQLite yang
disertakan (Debian 12, Ubuntu 22.04, RHEL 9 dan sesudahnya;
`debian:bookworm-slim`, distroless `cc-debian12`), 2.18 untuk launcher saja
(`--no-sqlite`). Image tanpa glibc, seperti Alpine biasa, tidak bisa
menjalankannya. `libcrypt.so.1` (libxcrypt) opsional: bila terpasang,
bcrypt berjalan di library itu, dan bila tidak, di Dart.

### Mengapa AOT Bundle Menjadi Terobosan?
<!-- sha256:0a2c0247a83d -->

1. **Tanpa SDK atau Runtime di Server:**
   Server produksi tidak perlu menginstal Dart SDK, tidak perlu interpreter runtime, dan tidak membawa folder dependensi raksasa seperti `vendor/` atau `node_modules/`. Bundle langsung berjalan apa adanya di host Linux yang memiliki glibc 2.34 atau lebih baru.
2. **Cold Start Cepat (*sekitar 11 ms sampai respons pertama*):**
   Tanpa overhead *bootstrapping* per-request seperti PHP atau startup V8 engine seperti Node.js, Daravel langsung menjalankan kode mesin hasil kompilasi. Ini sangat ideal untuk arsitektur serverless autoscaling seperti **Google Cloud Run, AWS Fargate, atau Kubernetes KEDA** yang dapat melakukan *scale-to-zero*.
3. **Image Container yang Ramping:**
   Daravel berjalan di dalam image *Distroless* atau *Debian Slim* minimalis: dengan `dartisan build --docker --distroless`, image proyek baru berukuran sekitar 84 MB ([Docker](#docker)), tanpa interpreter, extension, atau `vendor/` yang harus dibawa seperti pada image PHP-FPM, sehingga transfer CI/CD lebih singkat dan biaya registry container lebih rendah.
4. **Optimasi Tertutup (*Tree-Shaking & Closed-World*):**
   Compiler AOT secara otomatis membuang (*dead-code elimination*) seluruh fungsi dan class yang tidak pernah dipanggil dari `main()`, menghasilkan program yang ramping dan aman dari serangan *gadget-chain*.

---

## Panduan Lengkap: Dari Build Sampai Deploy
<!-- sha256:67e6d6e36ad0 -->

Berikut adalah panduan langkah demi langkah mempersiapkan, mem-build, dan mendeploy aplikasi Daravel ke lingkungan produksi:

```
  ┌────────────────┐     ┌────────────────┐     ┌────────────────┐     ┌────────────────┐
  │ 1. PERSIAPAN   │ ──> │ 2. KOMPILASI   │ ──> │ 3. DEPLOYMENT  │ ──> │ 4. OPERASIONAL │
  │  • doctor      │     │  • native AOT  │     │  • Cloud Run   │     │  • health probe│
  │  • env:encrypt │     │  • Docker      │     │  • VPS/systemd │     │  • maintenance │
  └────────────────┘     └────────────────┘     └────────────────┘     └────────────────┘
```

---

## 1. Persiapan & Audit Pra-Build
<!-- sha256:eb3e530978f3 -->

Sebelum mem-build bundle, lakukan verifikasi integritas konfigurasi:

```bash
# 1. Jalankan audit kesiapan produksi
dart run bin/dartisan.dart doctor --production

# 2. Enkripsi file konfigurasi environment agar aman di-commit
dart run bin/dartisan.dart env:encrypt --env=production
```

`dartisan doctor --production` mewajibkan `APP_ENV=production` dan memeriksa keterjangkauan database, kunci aplikasi (`APP_KEY`), hashing password (`HASH_VERIFY`, `BCRYPT_ROUNDS`), proteksi route `/metrics`, dan memastikan driver queue bukan `sync`; lihat [Konfigurasi](configuration.md). Dengan `withSession()` dan `APP_URL` `https`, cookie sesi yang tidak Secure (`SESSION_SECURE_COOKIE=false`, yang ditulis `dartisan install session` sebelum 1.31) adalah peringatan, jadi `doctor --production` gagal sampai baris itu dihapus atau diisi `true`. Job yang masih menunggu di queue database hanya catatan, bukan kegagalan, sehingga antrean tidak pernah menghalangi deploy yang akan menghabiskannya.

---

## 2. Kompilasi Native Bundle
<!-- sha256:2a63e0c37144 -->

Daravel menyediakan perkakas build terintegrasi melalui CLI `dartisan build`:

```bash
dart run bin/dartisan.dart build             # → Menghasilkan build/server/bundle
dart run bin/dartisan.dart build --with-cli  # Menyertakan bin/dartisan di dalam bundle
```

`dartisan build` menjalankan `dart build cli`, yang mengompilasi AOT dan
menjalankan build hook: SQLite diunduh (hash-nya diverifikasi) dan diletakkan
di `bundle/lib/`. Salin seluruh direktori `bundle/` ke server lalu jalankan
`bin/server`. (`dart compile exe` tidak bisa dipakai karena menolak paket yang
punya build hook.)

`bin/server` tidak menerima argumen, kecuali satu; pengaturannya datang dari
environment dan `.env` (`APP_PORT`, `APP_ISOLATES`, …). Sejak 1.35.0
`bin/server.dart` dari proyek baru meneruskan argumennya ke
`serveWith(createApp, arguments: args)`, yang lalu mengatakannya dan berakhir
dengan exit code 64. Tanpa `arguments:`, `--port=8080` diabaikan. Yang satu itu
adalah `serve:swap`, yang tidak melayani apa pun dan meminta server yang
berjalan melakukan [swap](#menunggu-hasilnya).

Dengan `arguments: args`, server yang tidak bisa start (port-nya sudah dipakai,
sebuah pengaturan salah, sebuah provider tidak mencapai database-nya) menulis
`Error: …` ke stderr dan berakhir dengan exit code 1, sejak 1.38.0. Isinya satu
baris, atau sebuah daftar bila pemeriksaan konfigurasi menolak pengaturan;
`DARAVEL_DEBUG=true` menambahkan stack trace.

Bundle berisi executable dan library-nya, bukan file yang dibaca server dari
disk. `--include` menyalin file itu ke bundle di path relatif yang sama:

```bash
dart run bin/dartisan.dart build --with-cli \
  --include public --include database/migrations --include redis/lua
```

Path diperiksa sebelum kompilasi, dan sekali lagi terhadap bundle yang sudah
di-build sebelum penyalinan. Yang berikut ditolak, dan path yang tidak ada
menggagalkan build:

- path absolut, path drive seperti `C:public`, dan path di luar proyek,
  termasuk lewat symbolic link;
- `bin/` dan `lib/`, milik bundle, dengan nama apa pun yang dibuka file
  system sebagai keduanya (`LIB` di Windows dan macOS), juga link ke
  keduanya;
- file `.env`, termasuk lewat symbolic link;
- path yang memuat output build atau berada di dalamnya, seperti `build`.

Di dalam direktori yang disertakan, file `.env` dilewati (letakkan `.env` di
server) dan symbolic link tidak disalin: build menyebutkannya. Sertakan
target link itu sendiri, atau buat link-nya di server, seperti yang
dilakukan `storage:link` untuk `public/storage`. Named pipe, socket, dan
device juga tidak disalin. Setiap path diperiksa lagi tepat sebelum
disalin, lebih dulu disalin ke tempat sementara di dalam bundle, dan baru
dipindahkan ke tempatnya kalau penyalinan berhasil: salinan yang gagal
(disk penuh, atau file yang ternyata sudah menjadi symbolic link atau
hilang saat gilirannya tiba) tidak meninggalkan salinan setengah jadi dan
menggagalkan build. Direktori kosong tetap ada. `dart build` mengosongkan
direktori output lebih dulu, jadi aset yang sudah dihapus tidak
tertinggal. Proyek yang punya direktori `public/` tetapi tidak
menyertakannya mendapat pengingat.

Direktori output build dan direktori di atasnya (termasuk `build/` di root
proyek) dianggap tepercaya: akses tulis ke sana sudah cukup untuk
mengganti executable, jadi pemeriksaan di sisi bundle (bundle atau
direktori target yang berubah menjadi symbolic link) bersifat upaya
terbaik. Bagian lain pohon proyek diperiksa sebelum kompilasi, sekali lagi
sebelum setiap include disalin, dan entri demi entri; file yang ditukar
dengan link di antara pemeriksaannya dan penyalinannya tidak tertangkap,
karena `dart:io` menyalin berdasarkan path. Hanya symbolic link yang
dijaga: hard link adalah file itu sendiri dan ikut disalin.

Aplikasi di PostgreSQL atau MySQL tidak membutuhkan library SQLite di
bundle-nya:

```bash
dart run bin/dartisan.dart build --no-sqlite   # tanpa library SQLite di bundle/lib/ (sekitar 1,7 MB lebih kecil)
```

`--no-sqlite` men-set opsi build `source: system` milik `package:sqlite3`
hanya selama build (di pubspec root workspace untuk anggota workspace) lalu
mengembalikan file itu sesudahnya, juga setelah Ctrl+C atau `SIGTERM`,
sehingga `dart run` dan `dart test` tetap memakai SQLite bawaan yang biasanya
diandalkan test. Setelah `SIGKILL`, build berikutnya yang mengeluarkan bagian
itu. Opsi ini menolak bila
`DB_CONNECTION` bernilai `sqlite` (`--force` tetap mem-build, untuk server
yang punya `libsqlite3`); server yang kemudian membuka SQLite tanpa library
itu mendapat error yang menjelaskannya.

### Waktu build dan memori
<!-- sha256:cdafa7b08be6 -->

`dartisan build` mengompilasi seluruh aplikasi secara ahead-of-time; di
laptop prosesnya satu sampai tiga menit. Di WSL2 dengan proyek pada bind
mount Windows (`/mnt/d/...`) terukur sebelas menit, sebagian besar untuk
akses file: simpan checkout di filesystem Linux (atau build di CI, atau di
filesystem container itu sendiri) dan waktunya kembali turun. Bundle-nya
sekitar 15 MB.

Ukur kebutuhan production dari biner, bukan dari server development:
`dartisan serve --watch` menahan analyzer dan JIT VM di memori (sekitar 1 GB
pada aplikasi berukuran sedang), sedangkan biner AOT diam di sekitar 15 MB
dan tetap di ratusan megabyte rendah di bawah beban dengan beberapa isolate
(115 MB dengan satu, sekitar 330 MB dengan delapan, pada aplikasi yang
sama).

### Build di satu OS, jalankan di OS lain
<!-- sha256:e3e68aa172fd -->

`--target-os` dan `--target-arch` mem-build bundle untuk mesin lain,
misalnya server Linux dari laptop Windows:

```bash
dart run bin/dartisan.dart build --target-os=linux                    # Linux x64 dari Windows x64
dart run bin/dartisan.dart build --target-os=linux --target-arch=arm64
dart run bin/dartisan.dart build --target-os=linux --no-sqlite --force  # PostgreSQL/MySQL: tanpa unduhan SQLite
```

Kedua opsi diteruskan ke `dart build cli`, yang mengompilasi untuk target
dan menjalankan build hook untuk target itu: SQLite di bundle adalah
prebuilt untuk target (`libsqlite3.so` untuk Linux), dan executable-nya
`bin/server`, dengan `.exe` hanya untuk Windows. Dart SDK hanya bisa
cross-compile ke Linux (x64, arm64): bundle macOS atau Windows di-build di
sistem itu sendiri.

Terukur dengan starter di Windows x64 (Dart 3.13.4, build hook sudah
ter-cache):

| Perintah | Bundle | Waktu build |
| :-- | :-- | :-- |
| `build` (host, Windows x64) | `server.exe` 10,5 MB + `sqlite3.dll` 1,6 MB | sekitar 45 s |
| `build --target-os=linux` | ELF x86-64 `server` 10,9 MB + `libsqlite3.so` 1,7 MB | sekitar 20 s |
| `build --target-os=linux --target-arch=arm64` | ELF arm64 `server` 10,6 MB + `libsqlite3.so` 1,8 MB | sekitar 25 s |
| `build --target-os=linux --no-sqlite --force` | ELF x86-64 `server` 10,9 MB | sekitar 40 s, termasuk `dart run` untuk `dartisan` |
| `build --target-os=macos` | ditolak SDK: cross-compile hanya ke Linux | |

Bundle Linux x64 sudah dijalankan di WSL (Ubuntu 22.04), dan CI mem-build
bundle `--no-sqlite` di Windows lalu menjalankan smoke test-nya di Linux.
Bundle `--no-sqlite` yang membuka SQLite membutuhkan `libsqlite3.so` di
server (Debian/Ubuntu: `libsqlite3-dev`, atau link `libsqlite3.so` ke
`libsqlite3.so.0`).

Bila build berhenti dengan "Hash of downloaded file libsqlite3...", unduhan
SQLite dari GitHub gagal: `package:sqlite3` sebelum 3.9.1 tidak memeriksa
status HTTP, sehingga response error terlihat sebagai hash yang salah. `dartisan
build` menjelaskan hal ini; jalankan ulang, atau build dengan `--no-sqlite
--force` bila aplikasi memakai PostgreSQL atau MySQL.

## Docker
<!-- sha256:664e3da3fa33 -->

`dartisan build --docker` menulis `Dockerfile` multi-stage (builder Dart SDK,
runtime `debian:bookworm-slim`, user non-root, tanpa perlu SQLite sistem)
dan `.dockerignore`. Template `api` juga menyertakan `docker-compose.yml`
dengan PostgreSQL 16. Aplikasi referensi di repository ini menyertakan stage
runtime yang sama di `apps/daravel_starter/Dockerfile`, di-build dari root
repository (`docker build -f apps/daravel_starter/Dockerfile .`) karena ia
bagian dari pub workspace.

`dartisan build --docker --distroless` menulis stage build yang sama dengan
runtime [distroless](https://github.com/GoogleContainerTools/distroless)
(`gcr.io/distroless/cc-debian12:nonroot`): glibc dan sertifikat CA, tanpa
shell, tanpa package manager, dengan user `nonroot`. Image proyek baru
berukuran sekitar 84 MB. Karena tidak ada shell, command dijalankan dengan
`docker exec <container> /app/bin/dartisan migrate --force`.

Setiap koneksi memegang satu file yang terbuka, dan batas bawaan Docker
untuk file yang terbuka bisa serendah 1024 (itu milik daemon-nya). Naikkan
bila server menerima lebih dari beberapa ratus koneksi sekaligus:
`docker run --ulimit nofile=65536:65536`, atau di Compose:

```yaml
services:
  app:
    ulimits:
      nofile: { soft: 65536, hard: 65536 }
```

## Port dan platform container
<!-- sha256:9237161a5757 -->

Server mendengarkan di `APP_HOST:APP_PORT` (`127.0.0.1:8000` secara default).
Di Cloud Run, Railway, Render, Fly.io, dan platform serupa yang menyuntikkan
variabel `PORT`, Daravel memakai port itu bila `APP_PORT` tidak di-set, lalu
bind ke `0.0.0.0` agar platform bisa menjangkaunya; `Dockerfile` yang
dihasilkan men-set `PORT=8080` sebagai default yang bisa ditimpa platform.
`SIGTERM` menuntaskan request yang sedang berjalan dalam `SHUTDOWN_TIMEOUT`.

## Konkurensi
<!-- sha256:f2491f91190a -->

`APP_ISOLATES=N` (atau `serve --isolates=N`) menjalankan supervisor dan N
worker isolate yang berbagi satu port. State per proses (rate limit,
penyimpanan cache `process`, lock, metrik) melewati coordinator, satu per
proses, berapa pun jumlah isolate-nya
([seberapa banyak yang dipikulnya](operations.md#seberapa-banyak-yang-dipikul-coordinator)). Mulailah
dengan satu isolate per vCPU, dalam batas
[yang dijalankan VM pada saat yang sama](#isolate-yang-berjalan-pada-saat-yang-sama),
lalu ukur (lihat [Performa](performance.md)).
SQLite `:memory:` tidak bisa dibagi antar-isolate. SQLite untuk
development, test, dan deployment dengan satu isolate; pakai PostgreSQL
untuk production dengan `APP_ISOLATES` lebih dari 1
([alasannya](database.md#sqlite-atau-postgresql)). Cara menentukan jumlah
isolate, koneksi, dan batas ada di [Operasional](operations.md).

Server mulai melayani setelah semua worker siap. Worker yang melaporkan
error, berhenti, atau belum siap dalam `SERVER_READY_TIMEOUT` (30 detik)
menggagalkan start, dan worker yang sudah siap dihentikan. Semua worker
melakukan boot pada saat yang sama, jadi pekerjaan provider saat boot
memakan waktu lebih lama daripada di satu isolate: naikkan batas waktunya
bila memang perlu, atau pindahkan pekerjaan itu dari boot. Worker yang
kemudian berhenti tanpa
diminta dijalankan lagi setelah 1 detik, lalu setelah 2, 4, dan 8 detik
seiring bertambahnya henti seperti itu dalam satu menit. Henti tak terduga
yang kelima dalam satu menit adalah crash loop: server berhenti, dan
`Application.serveWith` mengembalikan exit code 1, yang dipasang
`bin/server.dart` hasil generate sebagai exit code proses.

Di Windows, `dart:io` tetap memberikan koneksi baru ke worker isolate yang
crash, atau yang terpaksa dimatikan karena terblokir atau tidak siap pada
waktunya. Koneksi seperti itu menunggu sampai koneksi berikutnya datang, lalu
koneksi berikutnya itu bisa menunggu menggantikannya: jeda singkat bila
traffic terus mengalir, timeout di client bila traffic sedikit. Karena itu
supervisor langsung menjalankan garbage collection pada proses itu setiap kali
sebuah worker berakhir seperti itu, sehingga bagian worker itu atas port
dilepas. Semua isolate menunggu sementara itu, makin lama bila heap makin
besar; sebuah warning di log menyebut lamanya. Koneksi yang diberikan ke
worker yang terblokir sebelum worker itu dimatikan masih bisa menunggu seperti
itu. Bila garbage collection tidak bisa dijalankan, sebuah error di log
mengatakannya: jalankan ulang server. Beberapa proses berisi satu isolate
(`APP_PROCESSES` dengan `APP_ISOLATES=1`, [di bawah](#beberapa-proses)) tidak
mengalami hal ini, karena masing-masing punya port sendiri.

### Isolate yang berjalan pada saat yang sama
<!-- sha256:f8dac425e537 -->

Semua isolate dalam satu proses adalah satu grup bagi Dart VM: isolate
utama, isolate HTTP, isolate hashing, worker `Concurrency.run`, queue
worker, scheduler, dan worker yang di-embed, serta isolate yang di-spawn
aplikasi sendiri. VM menjalankan sejumlah tetap isolate pada saat yang
sama: **16 dengan flag bawaan**, termasuk isolate utama. Satu isolate lagi
yang punya pekerjaan menunggu salah satu isolate lain, juga saat ada core
yang menganggur. Isolate yang berada di dalam pemanggilan native yang
memblokir (FFI) dihitung sedang berjalan selama pemanggilan itu
berlangsung.

Diukur pada Dart 3.14 di Linux 64-bit, hasil kompilasi maupun lewat
`dart run`, dengan program di
[issue #574](https://github.com/daravel-dev/daravel/issues/574): di
samping 15 isolate yang masing-masing berada di dalam pemanggilan native
selama 450 ms, timer 20 ms di isolate utama menyala tepat waktu (terlambat
0,1 ms); di samping 16 isolate seperti itu, timer tersebut terlambat
120 ms setiap kali. Issue itu memuat batas yang sama untuk program hasil
kompilasi di Windows: terlambat 12 ms di samping 15, 136 ms di samping
16.

Yang bisa sibuk bersamaan dalam satu proses server:

| Isolate | Jumlah |
| :-- | :-- |
| HTTP | `APP_ISOLATES`; bila lebih dari satu, ditambah isolate utama di sampingnya |
| Hashing | sampai `HASH_CONCURRENCY` untuk **setiap** isolate HTTP: setiap isolate punya pool sendiri. Bila tidak diatur, sisa dari batas itu (di bawah) |
| `Concurrency.run` | sampai `Concurrency.maxWorkers` (yang lebih kecil di antara jumlah prosesor dan 4) untuk setiap isolate yang memanggilnya |
| Yang di-embed | satu untuk `--embed-queue` (atau sebanyak yang disebut `SERVER_EMBED_QUEUE_WORKERS`), satu untuk `--embed-scheduler`, satu untuk setiap `--embed-worker` |
| Isolate aplikasi sendiri | setiap isolate yang di-spawn aplikasi |

Dengan `APP_ISOLATES=8` di delapan core tanpa pengaturan lain, jumlahnya
1 + 8 × (1 + 1 + 4) = 49 (dengan `HASH_CONCURRENCY=8`, 105).
`dartisan doctor` menampilkan catatan, dan `serve` mencatat warning saat
mulai di production, bila jumlah itu melebihi yang dijalankan VM pada saat
yang sama. Keduanya menghitung isolate HTTP beserta isolate hashing dan
worker `Concurrency` masing-masing, isolate utama, dan isolate yang
di-embed; keduanya tidak bisa menghitung isolate yang dijalankan sendiri
oleh isolate yang di-embed atau oleh aplikasi.

Bila tidak diatur atau `0`, `HASH_CONCURRENCY` adalah sisa batas itu untuk
setiap isolate HTTP sesudah isolate HTTP, isolate utama di samping
beberapa isolate HTTP, isolate yang di-embed, dan worker `Concurrency`
setiap isolate HTTP dihitung: paling banyak bagian prosesor untuk isolate
itu, tetapi 2 untuk setiap isolate dari beberapa isolate HTTP bila bagian
itu lebih kecil (tidak pernah lebih dari jumlah prosesor), dan paling
sedikit 1. Isolate hashing milik satu isolate HTTP tidak mengambil login
isolate HTTP lain, dan koneksi tidak terbagi rata di antara isolate HTTP,
sehingga dengan 1 per isolate login menunggu di satu isolate sementara
isolate hashing isolate lain menganggur (diukur di 2 prosesor: 87% dari
login satu isolate HTTP, 100% dengan 2 per isolate). Dengan flag bawaan dan empat worker `Concurrency`, hasilnya 11 untuk satu
isolate HTTP (di sebelas prosesor atau lebih), 2 untuk setiap isolate dari
dua (di dua prosesor atau lebih), dan 1 untuk setiap isolate dari tiga
atau lebih; dengan `DART_VM_OPTIONS=--new_gen_semi_max_size=64` (32
sekaligus), 27 untuk satu, 10 untuk setiap isolate dari dua, dan 5 untuk
setiap isolate dari tiga, di 27, 20, dan 15 prosesor atau lebih. Sebelum 1.28.0 bawaannya satu per prosesor: mulai 16 prosesor, hash
dari satu isolate HTTP saja bisa memenuhi batas itu, dan saat lonjakan
login, isolate HTTP dan isolate utama berhenti menjawab sampai salah satu hash
selesai, sementara core menganggur. `HASH_CONCURRENCY=<jumlah prosesor>`
mempertahankan angka lama itu.

Terukur di host Linux 48 core, server hasil kompilasi yang dipatok ke 16
core-nya, di bawah 64 koneksi login gagal (masing-masing satu pemeriksaan
bcrypt dengan cost 12) dan 4 koneksi yang meminta `/up` pada saat yang
sama, dua kali jalan masing-masing 10 detik: dengan satu isolate HTTP,
satu per prosesor (48) menjawab `/up` dengan p99 123 sampai 125 ms dan 80
login per detik; bawaan baru (11), 0,5 ms dan 56 login per detik. Dengan
dua isolate HTTP, 126 ms dan 81 login per detik; bawaan baru (2 per
isolate), 0,3 sampai 0,4 ms dan 20 login per detik. Dengan
`DART_VM_OPTIONS=--new_gen_semi_max_size=64`, bawaan saat itu (27; 10 per
isolate) memberi, dalam satu kali jalan, 4,0 dan 3,7 ms serta 78 dan 76
login per detik: lebih banyak hash sekaligus, dengan isolate HTTP tetap
menjawab, membutuhkan batas yang lebih besar atau beberapa proses. Dengan
dua isolate HTTP atau lebih, bawaan ini menyisakan tempat untuk worker
`Concurrency` setiap isolate, bagi aplikasi yang memanggil
`Concurrency.run` saat lonjakan login; di situ,
`--new_gen_semi_max_size` yang lebih besar di `DART_VM_OPTIONS` (64
mengembalikannya untuk dua isolate HTTP di 16 core; lebih banyak isolate
HTTP atau core membutuhkan lebih besar lagi) adalah cara mendapatkan
kembali throughput login tanpa macet, bukan `HASH_CONCURRENCY` yang lebih
tinggi. (Bawaan yang pertama kini 16: paling banyak satu per prosesor yang
boleh dipakai server, dan server itu dipatok ke 16.)

Agar tetap dalam batas itu:

- Turunkan `HASH_CONCURRENCY` bila Anda mengaturnya. N isolate HTTP
  melakukan hashing sampai N × `HASH_CONCURRENCY` password sekaligus:
  dengan `APP_ISOLATES=8` di delapan core, `HASH_CONCURRENCY=1` sudah
  menaruh satu hash di setiap core.
- Jalankan proses, bukan isolate tambahan
  ([`APP_PROCESSES`](#beberapa-proses), atau replika): setiap proses punya
  batasnya sendiri.
- Naikkan batasnya. Dengan `--new_gen_semi_max_size=<megabytes>`, VM
  menjalankan isolate sebanyak setengah angka itu pada saat yang sama
  (terukur: 16 → 8, 32 → 16, 64 → 32, 128 → 64; tanpa flag, perilakunya
  sama dengan 32). Server hasil kompilasi mengambil flag itu dari
  `DART_VM_OPTIONS` di environment prosesnya, berupa daftar yang dipisah
  koma dan tidak dengan yang lain
  (`DART_VM_OPTIONS=--new_gen_semi_max_size=64`): sesudah potongan yang
  diawali spasi, VM tidak membaca flag apa pun, dan nilai yang diikuti
  spasi diabaikan. VM tidak membaca `.env`, dan lewat `dart run` flag itu diberikan ke `dart` sendiri
  (`dart --new_gen_semi_max_size=64 run bin/server.dart`). Flag tersebut
  adalah ukuran terbesar tiap paruh new generation, sehingga proses juga
  bisa memakai lebih banyak memori.
- Taruh pemanggilan native yang memblokir (library C yang sinkron) di
  beberapa isolate saja, bukan satu isolate per pemanggilan yang sedang
  berjalan.

### Beberapa proses
<!-- sha256:7992b2634951 -->

Isolate berbagi satu heap, sehingga endpoint yang banyak melakukan alokasi
per request (seribu baris lebar yang di-decode dan di-encode menjadi JSON)
hanya sedikit terbantu oleh isolate tambahan: dalam pengukuran, empat
isolate tetap di throughput satu isolate, sedangkan empat proses memberi
2,6×. `APP_PROCESSES=N` (atau `serve --processes=N`) menjalankan N proses
server di port berurutan, `APP_PORT` sampai `APP_PORT + N - 1`,
menjalankan ulang proses yang mati, dan menghentikan semuanya bersama saat
`SIGTERM`; perintah ini mencetak blok `upstream` nginx untuk dipasang di
depannya (Caddy: `reverse_proxy` dengan alamat yang sama). Proses yang
berhenti tanpa diminta dijalankan lagi seperti worker isolate, setelah 1, 2,
4, dan 8 detik, dan henti seperti itu yang kelima dalam satu menit, dihitung
dari semua proses, menghentikan server dengan exit code 1. Selama masih ada
proses lain yang melayani, server tetap berjalan: crash loop itu dicatat di
log sebagai error, dan proses yang mati dijalankan lagi setelah 32 detik.
Proses yang dijalankan lagi tetapi tidak listen dalam `SERVER_READY_TIMEOUT`
(boot-nya macet) dihentikan seperti oleh `SIGTERM`, dan dimatikan paksa bila
masih berjalan setelah `SHUTDOWN_TIMEOUT` (di Windows langsung dimatikan
paksa). Itu juga dihitung sebagai henti seperti itu, dan jeda sebelum percobaan
berikutnya makin panjang bila start macet berturut-turut, paling lama 32 detik. Proses lain tetap melayani, dan
[swap](#berganti-ke-rilis-baru) bisa mengambil alih kapan saja. Bila tidak ada
yang melayani, lima start berturut-turut yang tidak sampai listen juga
menghentikan server dengan exit code 1, berapa pun lamanya: dengan dua proses
dan timeout bawaan setelah kira-kira tiga menit. Process manager lalu
menjalankannya dari awal. Selama program lain memakai port milik proses yang
berhenti, proses itu tidak dijalankan: galat di log menyebut port-nya, dan tiap
percobaan dihitung sebagai satu henti lagi dan sebagai start seperti itu. Start
server juga memeriksa port-port itu, sebelum proses pertama dijalankan: sebuah
peringatan menyebut port yang dipakai program lain, dan start gagal bila port itu
masih dipakai setelah 10 detik, atau setelah `SERVER_READY_TIMEOUT` bila itu lebih
singkat. Bila server dari aplikasi ini dengan `APP_PORT` yang sama sudah
berjalan dan tidak sedang berhenti, misalnya karena server dijalankan dua kali
tanpa sengaja, start gagal setelah dua detik. Galatnya menyebut pid dan port-port
server itu, apa pun port-nya sejak swap atau dengan `APP_PROCESSES` yang lain, juga
selama salah satu prosesnya sedang dijalankan lagi. Server yang sedang berhenti
ditunggu di port yang dipakainya, selama waktu yang sama dengan program lain.
Begitu server itu tidak lagi listen, server yang baru dijalankan; `serve:swap`
menemukannya setelah request terakhir server yang lama selesai. Server dengan
`APP_PORT` lain berjalan di sampingnya dari `storage/` yang sama; server seperti itu
yang memakai port milik server ini ditunggu seperti program lain, dan disebut di
galatnya. Server yang file `storage/framework/server-<APP_PORT>.json`-nya dihapus
selama server itu berjalan hanya ketahuan dari port yang diminta keduanya: server
itu tidak bisa dibedakan dari yang sedang berhenti, atau yang berjalan di container
lain. Dua container yang berbagi `storage/` dan diberi host name yang sama
dianggap satu mesin, kecuali bila pid server-nya sama di keduanya, misalnya 1:
beri masing-masing host name atau `APP_PORT` sendiri.
Pemeriksaan port ini tidak diulang:
program yang mengambil sebuah port di antara pemeriksaan ini dan saat
prosesnya listen dikira proses itu, sampai proses itu berhenti karena port-nya terpakai.
Database yang mati bukan alasan untuk berhenti: proses-prosesnya tetap listen
tanpanya, dan `/up/ready` menjawab 503 sampai database itu kembali. Hanya
aplikasi yang menunggu database di boot-nya sendiri (service provider yang
menjalankan query) yang tidak sampai ke sana. Setiap
proses punya penyimpanan cache `process`, rate limit, dan lock sendiri, sehingga
server menolak start sampai `CACHE_STORE`, `CACHE_LIMITER`, dan
`QUEUE_UNIQUE_LOCK_STORE` menunjuk ke `database` atau Redis
(`APP_PROCESSES_ALLOW_UNSHARED_STATE=true` menerima state per proses).
Penyimpanan dinilai menurut `scope` nilai dan lock-nya, apa pun namanya, juga
yang buatan sendiri (`withCacheStore`, `CacheManager.extend`): proses-proses
berbagi yang ber-scope `StateScope.cluster`, dan yang ada di disk dan
mengimplementasikan `MachineCacheStore`, seperti penyimpanan `file`. `CACHE_LIMITER=process`, juga bila tidak diset, selalu
berarti penyimpanan bawaan.
Gabungkan dengan `APP_ISOLATES` untuk endpoint yang terikat I/O: empat
proses berisi dua isolate di mesin delapan core. Platform container
melakukan hal yang sama dengan replika; pakai satu proses per replika di
sana ([Beberapa replika](#beberapa-replika)).

### Akibat isolate yang hilang
<!-- sha256:85b7f8e40073 -->

Isolate yang berakhir tanpa sempat menutup diri (`OutOfMemoryError`, stack
overflow, worker yang dimatikan karena loop-nya macet) ikut membawa request yang
sedang dikerjakannya: tidak ada lagi kode yang bisa menjawabnya. Apa lagi yang
hilang bergantung pada engine-nya. Diukur dengan dua isolate dan 2.000 request
per detik selama 30 detik, dengan satu isolate dimatikan di tengahnya:

| | `dart:io` | native, dengan `relic` |
|---|---|---|
| server | mengganti isolate itu dan terus melayani | berakhir dengan exit code 1 setelah 1,1 detik |
| request tanpa jawaban | 23 dari 60.000, di koneksi milik isolate itu | 1.690 di koneksi yang terputus, dan 4.277 ditolak sampai prosesnya berjalan lagi 2 detik kemudian |

[Engine native](#engine-http-native-eksperimental) dengan
[core milik Daravel sendiri](#core-milik-daravel-sendiri) mengganti isolate itu
seperti `dart:io`. Dengan `relic`, yang melayani kalau build tidak punya library
core itu, jalankan paling sedikit dua proses di
belakang proxy: dengan `APP_PROCESSES=2`, proses yang lain menjaga server tetap
hidup selama yang pertama dimulai lagi, dan hanya request di proses
yang hilang yang terputus. Di kedua engine, proxy yang mencoba ulang `GET` ke
proses lain menutupi sebagian besar sisanya; untuk penulisan, itu butuh
[`.idempotent()`](routing.md#percobaan-ulang-yang-aman).

### Akibat sebuah gangguan
<!-- sha256:2758e44dce24 -->

Bukan hanya isolate yang bisa berakhir. Inilah lamanya klien merasakannya ketika
satu bagian dari sistem yang utuh dimatikan, dihentikan, atau dibekukan: dua
proses dengan masing-masing dua isolate, satu queue worker, dua scheduler,
PostgreSQL, dan Redis yang menyimpan datanya, di satu laptop dengan kira-kira 180
request per detik, setiap bagian beberapa kali. Untuk bagian dari aplikasi,
waktunya dihitung dari kejadian itu sampai request terakhir yang gagal
atau makan waktu lebih dari setengah detik:

| | Median | Terburuk | Yang dilihat klien |
|---|---|---|---|
| satu proses server dimatikan | 0,1 detik | 0,1 detik | request-nya terputus, kira-kira 6; proses yang lain terus melayani |
| swap ke rilis baru | 0 | 0 | tidak ada |
| server di-restart dengan `SIGTERM` | 3,5 detik | 4,0 detik | koneksi baru ditolak sampai server mendengarkan lagi |
| seluruh server dimatikan | 2,3 detik | 2,3 detik | sama, dan request-nya terputus, kira-kira 10 |
| supervisor dari `APP_PROCESSES` dimatikan | 2,7 detik | 6,6 detik | sama seperti restart: proses-prosesnya menyelesaikan request yang ada, lalu berakhir |
| queue worker atau scheduler dimatikan atau di-restart | 0 | 0 | tidak ada; job berikutnya berjalan setelah kira-kira 2,5 detik. Job yang sedang dikerjakan worker yang dimatikan berjalan lagi setelah [`retry_after`](background.md#percobaan-timeout-dan-retry_after), sedangkan worker yang diminta berhenti menyelesaikannya dulu |
| disk untuk log penuh | 0 | 0 | tidak ada; baris log hilang, dan log mengatakannya satu kali |

Sebagian besar dari detik-detik itu adalah `RestartSec=2` pada
[unit-nya](#vps-dengan-systemd-dan-caddy). Laptop itu sendiri kadang
berhenti sejenak, dan itu ikut terhitung di kolom terburuk. Untuk sebuah store,
waktunya dihitung sejak store itu kembali:

| | Median | Terburuk | Yang dilihat klien selama store itu tidak ada |
|---|---|---|---|
| PostgreSQL dimatikan atau di-restart | 0,3 detik | 1,6 detik | `503` dengan `Retry-After` |
| koneksi PostgreSQL diakhiri | 0 | 0,5 detik | paling banyak 2 request dengan `503`; pool membuka koneksi baru |
| PostgreSQL membeku 1 sampai 8 detik | 0 | 3,2 detik | request menunggu, lalu dijawab; begitu semua koneksi pool dipegang request yang menunggu, request baru mendapat `503` dengan `Retry-After` ([alasannya](#pool-yang-tidak-memberi-koneksi-sama-sekali)) |
| Redis dimatikan | 0 | 0,7 detik | `503` untuk penulisan dengan key dan untuk yang mengirim job; pembacaan tetap jalan |
| Redis membeku 1 sampai 8 detik | 0 | 0,9 detik | sama, setelah timeout perintahnya |

Dalam semua percobaan ini tidak ada penulisan yang sudah dijawab sukses yang
hilang, dan tidak ada job yang hilang. Penulisan dengan key berjalan dua kali di
tempat [`.idempotent()`](routing.md#percobaan-ulang-yang-aman) mengatakannya bisa
terjadi, yaitu ketika prosesnya dimatikan di antara commit dan penyimpanan
jawaban; bila tabelnya punya index unik pada key itu, yang kedua ditolak. Redis
yang tidak menyimpan berkas melupakan job dan key
([Konfigurasi](redis.md#konfigurasi)).

### Berganti ke rilis baru
<!-- sha256:8c8ee269e2eb -->

Dengan `APP_PROCESSES` di atas 1, atau dengan
[`SERVER_SWAP=true`](#satu-proses-yang-bisa-swap), `SIGHUP` ke supervisor
mengganti prosesnya dengan proses baru tanpa satu request pun ditolak:

1. Supervisor menjalankan generasi baru dari apa yang sekarang ada di
   path tempat ia dijalankan (arahkan symlink `current` ke rilis baru
   lebih dulu), di bank port yang lain: `APP_PORT + N` sampai
   `APP_PORT + 2N - 1`, lalu kembali ke bank pertama pada swap
   berikutnya. Blok `upstream` yang dicetak mencantumkan kedua bank.
2. Supervisor menunggu sampai setiap proses baru menjawab `/up/ready`
   dengan `200` (health path dari `withRouting`, ditambah `/ready`; port
   yang menerima koneksi bila tidak ada), dalam `SERVER_READY_TIMEOUT`
   (30 detik). Itu mencakup seluruh start sebuah proses, termasuk
   isolate-isolatenya.
3. Lalu generasi lama dihentikan seperti oleh `SIGTERM`: `/up/ready`
   menjawab `503`, proses berhenti menerima koneksi, dan request yang
   sedang berjalan selesai dalam `SHUTDOWN_TIMEOUT`. Sejak itu proses
   yang mati dijalankan ulang dari rilis baru, dan hitungan crash mulai
   dari nol.

Bila proses baru mati, atau tidak siap tepat waktu, generasi lama tetap
melayani dan generasi baru dihentikan seperti oleh `SIGTERM`: prosesnya yang
sudah siap mungkin sedang melayani request, dan request itu diselesaikan.
Setelah itu log mencatat `Swap rolled back: <alasan>`, beserta jawaban
terakhir dari readiness-nya.
Port bank lain yang sudah dipakai (aplikasi lain di `APP_PORT + N`)
menolak swap sebelum apa pun dijalankan, begitu juga proses di sana yang
diminta oleh swap atau restart sebelumnya dan belum dijalankan oleh sistem.
Proses baru baru dianggap
siap bila menjawab dengan token generasinya, sehingga server lain di
port-nya tidak pernah dikira proses itu. `SIGHUP` selama swap berjalan,
atau sebelum setiap proses dari server yang baru dijalankan mendengarkan,
ditolak dengan peringatan, tidak diantrekan. Dijalankan di terminal,
`SIGHUP` adalah hangup terminal (sesi ssh ditutup) dan menghentikan
server seperti `SIGTERM`; swap ditujukan untuk server yang berjalan tanpa
terminal (systemd, container, `nohup`). Container yang diberi terminal
(`docker run -t`, Compose `tty: true`) juga memilikinya: di sana `SIGHUP`
menghentikannya, bukan melakukan swap.

`/up/ready` harus menjawab supervisor tanpa autentikasi dari `127.0.0.1`
(`APP_HOST`): di balik middleware autentikasi, `401`, `403`, `404`, atau
redirect membuat setiap swap di-rollback setelah timeout. Supervisor
mengirim token-nya di `x-daravel-process-token`, dan route yang ditambahkan
`withRouting` menjawab dengannya; route `/up/ready` buatan sendiri juga
harus memantulkannya. Tanpa token itu swap di-rollback, dan proses yang
pernah dijalankan lagi setelah berhenti tidak dihitung sebagai proses yang
masih melayani saat proses lain mengalami crash loop; proses yang berjalan
sejak start atau swap terakhir dihitung dengan jawaban apa pun. Dengan
`APP_HOST` yang bukan alamat loopback, token itu melintasi jaringan tanpa
enkripsi: token hanya membedakan proses anak dari server lain, dan tidak
memberi hak apa pun.

Selama drain kedua generasi berjalan: apa yang dijalankan
`SERVER_EMBED_SCHEDULER` dan `SERVER_EMBED_QUEUE` (scheduler, worker
queue) berjalan di proses lama dan baru sampai `SHUTDOWN_TIMEOUT`. Beri
task terjadwal yang harus berjalan sekali `onOneServer()` atau
`withoutOverlapping()`, di cache store bersama.

Proxy harus mengirim request hanya ke proses yang sudah siap: Caddy dengan
`health_uri /up/ready` (dan `lb_try_duration`), HAProxy dengan
`option httpchk GET /up/ready`. nginx tanpa health check aktif mengirim
request ke proses baru begitu proses itu listen, sebelum siap, jadi di
sana kesiapannya hanya menentukan apakah swap dilanjutkan. Blok yang
dicetak memberi setiap server `max_fails=0`: tanpa itu koneksi yang
ditolak ke bank yang menganggur menandainya mati selama `fail_timeout`
(10 detik), dan nginx tidak akan mengirim request ke generasi baru selama
itu.

```
reverse_proxy 127.0.0.1:8000 127.0.0.1:8001 127.0.0.1:8002 127.0.0.1:8003 {
    health_uri /up/ready
    health_interval 1s
    lb_try_duration 5s
}
```

Isi `SHUTDOWN_DRAIN_DELAY` dengan interval pemeriksaan proxy (`1s` di
sini): proses lama lalu tetap membuka port-nya selama itu, dengan
`/up/ready` menjawab `503`, sebelum menutupnya. Tanpanya, request yang
dikirim proxy tepat saat port ditutup akan di-reset: nginx dan Caddy
mencoba ulang `GET`, bukan `POST`. Delay itu diambil dari waktu yang
dimiliki request yang sedang berjalan dalam `SHUTDOWN_TIMEOUT`, jadi
paling lama setengahnya (yang lebih panjang dipotong, dengan peringatan
saat start).

Swap menjalankan executable yang sama dengan argumen yang sama, jadi
cocok untuk binary AOT di balik symlink (`/srv/app/current/bin/server`): build
rilis baru di samping yang lama, pindahkan symlink, kirim `SIGHUP` dengan
[`bin/server serve:swap`](#menunggu-hasilnya), yang memberi tahu hasilnya.
Tidak tersedia di Windows.

Jalankan server lewat symlink itu: dengan path lengkapnya, atau di shell setelah
`cd /srv/app/current` sebagai `./bin/server` (sejak 1.36.0). Server yang
dijalankan dengan path rilisnya, atau yang ditemukan lewat `PATH`, menjalankan
rilis yang sama lagi di setiap swap.

Jalankan server di direktori rilisnya (`WorkingDirectory=/srv/app/current`).
Dengan begitu setiap proses berjalan di direktori rilis asal programnya,
termasuk proses yang belakangan dijalankan ulang: dari sanalah `.env`,
`public/`, `storage/`, dan path relatif database SQLite dibaca. Rilis
sebelumnya boleh dihapus setelah swap selesai. File yang harus bertahan
melewati pergantian rilis disimpan di direktori bersama yang ditautkan oleh
setiap rilis: `.env`, `storage/`, dan database SQLite, yang perlu path
absolut bila tidak berada di `storage/`. `public/` adalah bagian dari rilis.
Server yang dijalankan di direktori yang tidak memuat bundle-nya, atau yang
memuat semua rilis, memakai direktori itu untuk setiap proses, dan `basePath`
absolut di `Application.configure` dipakai apa adanya. Bila direktori tempat
sebuah proses seharusnya berjalan sudah tidak ada, log mencatatnya sebagai
error dan proses itu berjalan di direktori bundle-nya.

Tempat dan ukuran server dibaca satu kali, saat server dijalankan:
`APP_PROCESSES`, `SERVER_SWAP`, `APP_HOST`, `APP_PORT`, `APP_ISOLATES`,
`DB_POOL_SIZE`, `SERVER_EMBED_*`, `SERVER_MEMORY_*`, `SERVER_READY_TIMEOUT`, dan
`SHUTDOWN_TIMEOUT`, batas waktu sebelum supervisor membunuh proses yang belum
selesai drain. Mengubah salah satunya perlu restart, bukan swap. Rilis yang
`.env`-nya memakai penyimpanan
yang tidak dibagi antarproses, atau yang ditolak `APP_CLUSTERED=true`,
di-rollback, sama seperti server dengan pengaturan itu menolak start.

#### Satu proses yang bisa swap
<!-- sha256:544bad74d272 -->

`SERVER_SWAP=true` (sejak 1.36.0) memberi server satu proses sebuah supervisor
juga: supervisor menjalankan server sebagai proses tersendiri di `APP_PORT`, dan
rilis berikutnya di `APP_PORT + 1`, lalu kembali lagi. Tanpa pengaturan ini
tidak ada yang berubah. Semua yang dijelaskan di atas berlaku, dengan perbedaan
berikut dari beberapa proses:

- `CACHE_STORE`, `CACHE_LIMITER`, dan `QUEUE_UNIQUE_LOCK_STORE` boleh tetap
  `process`: hanya satu proses yang melayani pada satu waktu. Setelah swap
  isinya mulai dari kosong, seperti setelah restart, dan selama drain proses
  lama dan proses baru masing-masing menghitung dan mengunci sendiri. Pakai
  `database` atau Redis untuk lock yang harus tetap berlaku saat itu.
- Proses yang mati dijalankan lagi setelah satu detik, seperti oleh systemd, dan
  selama itu tidak ada yang melayani.
- Worker tertanam (`SERVER_EMBED_*`) berpindah ke rilis baru: di sana worker itu
  baru mulai setelah rilis itu mengambil alih, dan tidak pernah mulai di rilis
  yang di-rollback. Sementara itu rilis lama menyelesaikan task dan job yang
  sedang berjalan, jadi selama itu keduanya tumpang tindih, dan task di menit
  yang sama bisa berjalan di keduanya. Dengan `QUEUE_UNIQUE_LOCK_STORE` di
  `database` atau Redis, yang dibagi kedua rilis, `onOneServer()` membatasinya
  menjadi satu kali dan `withoutOverlapping()` mencegah dua yang bersamaan.
  Dengan store `process`, yang dimiliki setiap rilis sendiri-sendiri,
  `withoutOverlapping()` tidak mencegahnya, dan task dengan `onOneServer()`
  tidak pernah berjalan.
- Supervisor adalah satu proses tambahan. Ia tidak memegang koneksi database dan
  tidak menjawab request; untuk aplikasi starter yang sudah dikompilasi ia
  memakai memori 25 MB (20 MB miliknya sendiri) di samping 33 MB milik server
  dengan empat isolate, diukur di Windows. Selama swap server lama dan server
  baru berjalan berdampingan: sediakan ruang untuk keduanya di batas memori dan
  di jumlah koneksi database.

Perintah yang menentukan sendiri jumlah prosesnya (`serve --processes=1`,
`reverb:start`) mengabaikan pengaturan ini, begitu juga `serve --watch`.

#### Menunggu hasilnya
<!-- sha256:6ace30e30ca3 -->

`bin/server serve:swap` (sejak 1.36.0) mengirim `SIGHUP`, menunggu sampai swap
selesai, termasuk drain proses lama, lalu mencetak satu baris. Script deploy
cukup membaca exit code-nya:

| Kode | |
|---|---|
| 0 | rilis baru yang melayani |
| 1 | rilis sebelumnya tetap melayani: swap di-rollback atau ditolak, atau menjalankan rilis itu lagi karena server tidak dijalankan lewat symlink. Atau rilis baru lain yang melayani, yang kini dituju symlink itu, bukan rilis yang meminta. Barisnya menyebut alasannya |
| 2 | tidak ada server yang bisa swap di sini, server itu sedang dihentikan atau berhenti di tengah jalan, sebuah proses rilis baru mati setelah mengambil alih atau tidak dapat diberi tahu tentang itu dan sedang diganti, sebuah proses yang seharusnya tidak melayani lagi (dari rilis sebelumnya, atau dari rilis yang di-rollback) masih berjalan walau sudah di-kill, swap lain menyusul setelah swap ini dan perintahnya tidak tahu rilisnya sendiri (dijalankan dari source), atau waktunya habis |
| 64 | opsi yang tidak dikenal, atau ada beberapa server di sini dan `--port` tidak menyebut salah satunya |

Perintah ini menunggu selama waktu yang diberikan server untuk sebuah swap
(`SERVER_READY_TIMEOUT` dan `SHUTDOWN_TIMEOUT`, ditambah 12 detik), atau
`--timeout=<detik>`. `--port=<nomor>` menyebut `APP_PORT` salah satu dari
beberapa server. Di checkout, `dartisan serve:swap` melakukan hal yang sama.

Jalankan sebagai user server itu, di mesinnya (di dalam container-nya), dari
rilis yang baru. Server yang berjalan menulis apa yang dilakukannya ke
`storage/framework/server-<port>.json`, jadi `storage/` harus satu direktori
yang ditautkan oleh setiap rilis, di file system yang mendukung lock. Server
memegang lock `server-<port>.lock` selama ia berjalan: file yang ditinggalkan
server yang di-kill tidak dikira server yang masih berjalan, dan proses lain
yang kini memakai pid-nya tidak menerima sinyal itu. Begitu juga pid 1, yaitu
server yang menjadi proses pertama di container-nya: jalankan dengan init
(`docker run --init`). Server tanpa direktori `storage/` yang bisa ditulisi
tetap berjalan dan tetap bisa swap; `serve:swap` lalu menjawab 2, dan sebuah
peringatan di log server menyebut alasannya. Server yang dijalankan oleh versi
sebelum 1.36.0 tidak menulis file itu: deploy pertama 1.36.0 memerlukan restart.

`bin/server.dart` harus meneruskan argumennya, seperti di proyek baru:
`Application.serveWith(createApp, arguments: args)`. File dari sebelum 1.35
tanpa `arguments: args` malah menjalankan server kedua; sejak 1.36.0 hal itu
ditolak dengan kode 64 di Linux.

### Beberapa replika
<!-- sha256:22d5eb29e1ef -->

Replika dari satu server di belakang load balancer (Kubernetes, ECS, Cloud
Run, beberapa VM) sering masing-masing berjalan dengan `APP_PROCESSES=1`,
sehingga pemeriksaan di atas tidak melihatnya. Beri tahu server dengan
`APP_CLUSTERED=true`: server lalu menolak start, di setiap replika dan
berapa pun `APP_PROCESSES`-nya, selama salah satu setelan ini menyimpan
state di tempat yang tidak terlihat oleh replika lain:

| Setelan | Yang akan disimpan setiap replika untuk dirinya sendiri | Bersama |
| --- | --- | --- |
| `CACHE_STORE` | nilai cache, dan id token yang dicabut milik `auth.jwt` | `database`, `redis` |
| `CACHE_LIMITER` | rate limit (tidak diset: penyimpanan `process`) | `database`, `redis` |
| `QUEUE_UNIQUE_LOCK_STORE` | lock unique-job dan debounce, serta lock `withoutOverlapping` dan `onOneServer` milik scheduler | `database`, `redis` |

`memory` (`array`) dan `process` disimpan di satu proses, dan `file` di
satu mesin: replika jarang berbagi direktorinya, sehingga
`APP_CLUSTERED=true` menolaknya juga (pemeriksaan `APP_PROCESSES` saja
menerimanya, karena proses-proses di satu mesin berbagi direktori itu).
Replika yang penyimpanan `file`-nya ada di storage bersama butuh
`APP_PROCESSES_ALLOW_UNSHARED_STATE=true`, yang juga mematikan pemeriksaan
dua setelan lainnya. Penyimpanan buatan sendiri ditolak
kecuali scope-nya `StateScope.cluster`, apa pun namanya. Mode maintenance
adalah state lain yang akan disimpan setiap replika untuk dirinya sendiri:
simpan di penyimpanan bersama dengan `APP_MAINTENANCE_DRIVER=cache`
([Beberapa server](#beberapa-server)).

```dotenv
APP_CLUSTERED=true
CACHE_STORE=database
CACHE_LIMITER=database
QUEUE_UNIQUE_LOCK_STORE=database
```

Bila `APP_CLUSTERED` tidak diset, server production (`APP_ENV=production`)
dengan penyimpanan seperti itu tetap start, dan mencatat satu peringatan
saat boot yang menyebut penyimpanannya: bila aplikasi berjalan sebagai
beberapa replika, set `APP_CLUSTERED=true` dan pindahkan penyimpanan itu ke
`database` atau Redis; bila hanya satu instance, set `APP_CLUSTERED=false`
untuk membungkamnya. `APP_CLUSTERED=false` tidak memeriksa apa pun lagi
(pemeriksaan `APP_PROCESSES` tetap berjalan), dan
`APP_PROCESSES_ALLOW_UNSHARED_STATE=true` menerima state per instance di
keduanya; nilainya yang bukan boolean dibaca sebagai tidak diset untuk
peringatan, dan ditolak di tempat server akan menolak. Pemeriksaan berjalan
di tempat `Application.serveWith` melayani (`bin/server.dart`,
`dartisan serve`, `reverb:start`): dengan `APP_PROCESSES` di atas 1, di
proses induk setelah pemeriksaannya sendiri dan sebelum proses mana pun
start, lalu sekali lagi di setiap proses, tanpa peringatannya, karena swap
bisa menjalankan proses dengan `.env` lain; selain itu, sebelum queue dan
scheduler tertanam start. `queue:work`, `schedule:run`,
dan command lain tidak menjalankannya, jadi beri mereka environment yang
sama dengan replika. `dartisan doctor` melaporkan apa yang ditolak
`APP_CLUSTERED=true` atau `APP_PROCESSES` sebagai error; peringatannya tidak ikut dilaporkan,
karena akan menggagalkan `doctor --production`. Laravel tidak punya
pemeriksaan seperti ini (`CACHE_STORE` default-nya `database`): ini
tambahan Daravel.

File juga state: file yang ditulis satu replika di disk lokal tidak ada di
replika lain, sehingga tautan yang dilayani replika lain menjawab 404, dan
file itu ikut hilang bersama replikanya. Di tempat server memeriksa
penyimpanan, server juga memperingatkan, tanpa menolak start, tentang
setiap disk yang harus dibagi tetapi menyimpan file-nya di satu mesin
(disk lokal): dengan `APP_CLUSTERED=true` di setiap environment, dan bila
tidak diset di production, sama seperti untuk penyimpanan.
`dartisan doctor` mencatat hal yang sama. Sebuah disk harus dibagi bila
ada yang menyatakannya dengan `withSharedDisk`: media library
melakukannya untuk `MEDIA_DISK` ([Media library](medialibrary.md)), dan
aplikasi yang menyimpan upload di disk default-nya menyatakannya:

```dart
Application.configure(basePath: '.')
    .withSharedDisk(
      'FILESYSTEM_DISK',
      (config) => config.section<StorageConfig>().defaultDisk,
      holds: 'uploads',
    )
```

Disk default tidak diperiksa dengan sendirinya, karena setiap proyek
dimulai dengan `FILESYSTEM_DISK=local` dan banyak yang hanya menyimpan
file sementara di sana. `APP_PROCESSES` saja tidak memicu peringatan apa
pun: proses-prosesnya berbagi mesin, dan disk-nya. Gunakan disk yang
dibagi para replika (`s3`, [S3](s3.md)), atau sebutkan disk lokal yang
direktorinya di-mount setiap replika (volume NFS atau EFS) di
`FILESYSTEM_SHARED_DISKS=public,local`. Disk buatan Anda sendiri yang
bukan `LocalDisk` dianggap dibagi. `APP_CLUSTERED=false` dan
`APP_PROCESSES_ALLOW_UNSHARED_STATE=true` membungkam peringatannya.

## Konkurensi handler
<!-- sha256:d31556e9eae7 -->

Tanpa batas, worker memulai handler setiap request begitu `dart:io`
menyerahkannya.
Ketika handler-handler itu menunggu database yang sama, ratusan di
antaranya berjalan bersamaan, dan masing-masing menahan apa yang sudah
dimuatnya (baris, model, respons yang sedang disusun) sampai gilirannya di
database tiba. Garbage collector menelusuri memori itu berulang-ulang, dan
worker menjawab makin sedikit request per detik seiring makin banyak
koneksi yang dilayaninya.

`HTTP_MAX_CONCURRENCY=N` (`serve --max-concurrency=N`) membuat satu worker
menjalankan handler paling banyak N request sekaligus: middleware, route,
dan controller. Request di atas itu menunggu giliran, menurut urutan
kedatangan, sebelum handler-nya memuat apa pun. Giliran dikembalikan ketika
handler sudah mengembalikan respons atau melempar error, sebelum respons
ditulis dan sebelum `terminate()` berjalan, sehingga klien yang membaca
lambat, respons streaming atau SSE
([panggilan MCP yang diam](mcp.md#client-2026-07-28) menjadi itu setelah lima
detik), dan WebSocket yang terbuka tidak
menahan giliran. Body request dibaca oleh handler, sehingga klien yang
*mengirim* dengan lambat tetap menahan giliran, sampai body-nya tiba atau
`HTTP_REQUEST_TIMEOUT` mengakhiri handler: pasang proxy yang mem-buffer
body request di depan server yang menerima upload dari internet (nginx
melakukannya secara default). Timeout itu mencakup middleware route dan
controller-nya: global middleware buatan Anda yang membaca body, atau
menunggu hal lain, menahan giliran tanpa timeout. Health probe,
`/metrics`, dan broadcast yang dipublikasikan lewat API Reverb tidak
pernah menunggu. Batas ini berlaku per worker, seperti batas
[load shedding](#load-shedding).

Selama tidak diset, tiap worker memilih batasnya sendiri, dan tidak memasang
batas selama batas itu tidak ada gunanya
([`auto`](#membiarkan-worker-memilih-auto), di bawah).
`HTTP_MAX_CONCURRENCY=0` atau `off` mematikannya: setiap handler lalu langsung
dimulai. Kode yang membuat `ServeOptions` lewat constructor-nya (test,
`daravel_test`) tidak mendapat batas kecuali menyebutkannya.

Diukur dengan API Chirper dari `bench/chirper` (satu worker di satu core,
MySQL 8.4 dengan pool 10, k6 closed loop selama 15 detik pada endpoint
baca: 80% halaman index, 20% satu chirp; load shedding mati, tiga run tanpa
batas dan dengan 16, di mesin bersama), dalam request terjawab per detik:

| koneksi | tanpa batas | `HTTP_MAX_CONCURRENCY=16` | `8` | `32` |
| --- | --- | --- | --- | --- |
| 64 | 2 186, 2 179, 2 185 | 2 349, 2 346, 2 345 | 2 366 | 2 283 |
| 128 | 1 511, 1 520, 1 525 | 2 206, 2 214, 2 214 | 2 241 | 2 162 |
| 400 | 1 328, 1 324, 1 321 | 2 058, 2 061, 2 066 | 2 104 | 2 016 |

Pada 400 koneksi p99 turun dari 362 sampai 365 ms ke 207 sampai 209 ms,
dan memori worker dari 62 sampai 78 MiB ke 48 dan 49 MiB. Young generation
Dart VM yang lebih besar sebagai pengganti batas ini
(`DART_VM_OPTIONS=--new_gen_semi_max_size=64`) memberi 2 296, 2 086, dan
1 393 dengan tambahan memori 32 sampai 56 MiB, dan menambah 1 sampai 2%
di atas batas ini (2 369, 2 249, 2 089) dengan tambahan 24 sampai 32 MiB: batas
inilah setelan yang dipakai.

Memilih N: antara 8 dan 32 hasil pengujian itu hampir tidak berubah, dan 16
adalah titik awal yang wajar untuk worker yang handler-nya kebanyakan
menunggu database-nya sendiri. Handler yang lama menunggu sesuatu di luar
worker (API HTTP yang lambat, long polling) menahan gilirannya selama
menunggu, sehingga aplikasi dengan route seperti itu mengeset batas ke
jumlah penantian semacam itu yang diinginkan sekaligus, atau membiarkan
worker memilih: itu sebabnya default-nya `auto`, bukan sebuah angka. Ukur
dengan beban Anda sendiri sebelum menetapkannya.

Request yang menunggu giliran dihitung sebagai in-flight, sehingga
`HTTP_MAX_IN_FLIGHT` membatasi berapa banyak yang boleh menunggu, dan
`HTTP_MAX_QUEUE_DELAY` (500 ms di production) membatasi berapa lama: request
baru ditolak bila [antrean yang ditemuinya](#antrean-yang-ditemui-request)
akan membuatnya menunggu lebih lama dari itu; peringatannya lalu menyebut
`HTTP_MAX_CONCURRENCY`. Request yang sudah berada di antrean tetap di sana,
kecuali saat badai setelah menunggu satu setengah kali selama itu.
Di luar production batas delay mati, dan `HTTP_MAX_IN_FLIGHT` mati kecuali
diset: saat itu tidak ada yang membatasi antrean selain koneksi yang
terbuka.
`HTTP_REQUEST_TIMEOUT` mulai dihitung ketika handler mulai, dan sebuah
request menunggu selama handler di depannya berjalan. Dengan sebuah angka,
itu juga berlaku selagi server melakukan drain; dengan `auto`, seluruh
antrean dimulai saat itu, karena tidak ada lagi yang menyusul, kecuali bila
server berhenti di tengah badai. Handler yang
dihentikan timeout mengembalikan gilirannya sementara pekerjaannya masih
berlanjut, sehingga di belakang layanan yang tidak menjawab, lebih dari N
bisa sedang bekerja. Klien yang menyerah selagi request-nya menunggu tidak
terdeteksi: handler tetap berjalan ketika gilirannya tiba, sama seperti
tanpa batas ini. Di `/metrics`, `http_requests_in_flight` dan
`http_request_duration_seconds` menghitung dan mengukur handler yang
berjalan: request yang menunggu tidak termasuk di keduanya, sedangkan
waktu di access log memuat waktu tunggu itu.
`http_requests_waiting{worker="..."}` adalah jumlah request yang sedang
menunggu giliran saat ini, dan `http_handler_limit{worker="..."}` adalah
batas yang diterapkan worker (dengan `auto`, batas yang dipilihnya: 65536 selama
tidak ada yang ditahan); worker
tanpa batas tidak memiliki kedua series itu.

### Membiarkan worker memilih: `auto`
<!-- sha256:6137028dd506 -->

`HTTP_MAX_CONCURRENCY=auto` (`serve --max-concurrency=auto`), default-nya,
membuat tiap worker menentukan N sendiri. Worker mulai tanpa batas yang berlaku, dan
menahan request hanya selama itu ada gunanya: selama handler-nya mengantre
untuk koneksi pool database yang sibuk. Worker melihat tiap 5 ms berapa
handler yang menunggu koneksi, dan memutuskan tiap 50 ms.

- **Batas turun** ketika sebuah pool sibuk (menyerahkan paling sedikit 1 000
  koneksi per detik, atau diminta sebanyak itu selama tiap koneksi kembali
  dalam 100 ms, dan tetap dianggap sibuk sampai turun di bawah 500) dan
  lebih dari dua handler menunggunya pada setiap pengamatan. Handler yang
  menunggu saat itu hanya menahan apa yang sudah dimuatnya. Dalam satu
  langkah batas menjadi jumlah handler yang tidak menunggu pool itu, atau
  ukuran pool bila itu lebih besar, ditambah dua, agar selalu ada handler
  yang siap ketika sebuah koneksi dikembalikan. Handler yang sedang bekerja
  tidak dihentikan: worker hanya menerima lebih sedikit sampai cukup banyak
  yang selesai.
- **Batas hilang** ketika sudah sedetik tidak ada handler yang menunggu pool
  yang sibuk. Sebelum itu batas digandakan ketika pada setiap pengamatan ada
  request yang menunggu giliran dan pool sempat tidak punya antrean.
- **Handler yang menjalankan query demi query berjalan terus tanpa giliran.**
  Handler yang sudah 100 kali diberi koneksi (untuk satu query, atau untuk
  satu transaksi utuh), seperti ekspor, akan memegang gilirannya lama. Giliran itu diserahkan ke antrean terdepan, dan sejak itu
  apa yang ditunggunya tidak lagi menurunkan batas.
- **Lama menunggu giliran saja tidak menolak siapa pun, selama tidak ada yang
  datang di atasnya.** Dengan sebuah angka, lama itu dihitung sebagai
  queue delay. Pada batas yang dipilih worker sendiri, antrean yang menjadi
  lebih panjang daripada sebelumnya berarti beban melebihi kemampuan worker,
  dan request [ditolak](#antrean-yang-ditemui-request). Untuk antrean yang
  tidak begitu, yang dihitung adalah berapa lama sebuah
  query akan menunggu koneksi seandainya semua yang mengantre sudah masuk,
  sehingga [load shedding](#load-shedding) mulai kira-kira di titik yang
  sama seperti tanpa batas: request dengan banyak query mengantre lebih lama
  daripada penantian satu query mana pun. Worker menghitung semua yang
  mengantre seolah membutuhkan koneksi: bila banyak di antaranya tidak
  menjalankan query, worker bisa menolak request yang tanpa batas akan
  dijawab.
  Pada batas atas pilihan Anda, lama menunggu giliran tetap dihitung,
  seperti dengan sebuah angka.

Jadi worker yang menunggu layanan lain, query yang lambat, atau database
yang tidak menjawab berjalan seperti tanpa batas, begitu juga worker yang
memakai SQLite atau tanpa database: pool yang jarang menyerahkan koneksi
bukan alasan untuk menahan request. Handler lambat bisa menunda yang lain
bila sebuah pool yang sibuk sudah menurunkan batasnya, atau bila handler itu
memenuhi batas atas pilihan Anda. Keterlambatan event loop tidak ikut
menentukan.

Saat berlaku, batas berada di antara 4 dan 65 536, dan
`HTTP_MAX_CONCURRENCY=auto:8-64` memberi batas bawah dan atas pilihan Anda:
batas atas itu lalu selalu berlaku, juga untuk handler yang sudah
menyerahkan gilirannya. Worker mencatat perubahan pertama
batasnya di log pada level info, dan setelah itu paling banyak satu baris
per menit, ketika batas sudah menjadi dua kali atau setengahnya. Di Dart:
`ServeOptions(concurrency: HandlerConcurrency.auto())`.

Diukur seperti di atas, dengan load shedding pada default production 500 ms
dan 12 detik per pengujian, pengujian `16` dan `auto` secara bergantian.
Halaman 60 dan 200 query dikecualikan dari keduanya (di bawah tabel), dan
pool 50 diukur tanpa `16`:

| beban, request per detik | `HTTP_MAX_CONCURRENCY=16` | `auto` | tanpa batas |
| --- | --- | --- | --- |
| bacaan Chirper, 64 koneksi | 2 260, 2 316, 2 290 | 2 266, 2 272, 2 288 | 2 119 |
| sama, 128 koneksi | 2 167, 2 160, 2 172 | 2 157, 2 151, 2 163 | 1 477 |
| sama, 400 koneksi | 2 049, 2 069, 2 051 | 2 014, 2 015, 2 008 | 1 305 |
| sama, 400 koneksi, dua worker di dua core | 2 985, 2 993 | 3 004, 2 982 | 1 933, 1 882 |
| sama, 400 koneksi, pool 50 | | 1 722 | 1 239 |
| halaman dengan 20 query, 64 koneksi | 859, 878 | 855, 854 | 715, 735 |
| halaman yang sama, 400 koneksi | 853, 856 | 839, 825 | 653, 642 |
| halaman dengan 60 query, 400 koneksi | 99,9% ditolak | 256, 256 | 228, 226 |
| halaman dengan 200 query, 64 koneksi | 76% ditolak | 84, 83 | 81, 82 |

Halaman dengan 60 dan 200 query diukur belakangan, 15 detik per pengujian;
angka `16` untuk keduanya dan halaman 60 query tanpa batas berasal dari build
sebelum perubahan terakhir pada apa yang dihitung `auto` sebagai queue delay.
Pada bacaan Chirper dan halaman 20 query,
`auto` menurunkan batas satu kali ke 12 (52 dengan pool 50) dan batas itu
bertahan sampai pengujian selesai. Selama 60 detik hasilnya 2 037 per detik
pada 400 koneksi, di samping 2 051 dengan 16: beban dimulai tanpa batas, dan
awal itu lebih ringan bobotnya pada pengujian yang lebih lama. Memori worker
pada 400 koneksi bacaan Chirper 49 sampai 50 MiB, sama seperti dengan 16
(84 MiB tanpa batas).

Di tempat batas tidak membantu, dengan satu worker:

| beban | yang diukur | `auto` | tanpa batas | `16` |
| --- | --- | --- | --- | --- |
| 50 klien pada route yang menunggu 2 detik untuk layanan lain, 200 request cepat per detik | request cepat: p99 setelah 2 detik pertama, terlama dari semuanya | 0,6 ms, 13 ms | 0,5 ms, 23 ms | 5,9 detik, 6,0 detik, dengan 99,8% dari semua request ditolak |
| 80 request sekaligus yang masing-masing menunggu 10 ms untuk layanan lain | median | 17 ms | 17 ms | 34 ms |
| dua query 50 ms di tiap request, 200 koneksi, load shedding mati | request per detik | 99 | 99 | 98 |
| 20 klien pada ekspor dengan 4 000 query, 100 request cepat dan 100 bacaan per detik | request cepat: p99, terlama | 6,5 ms, 62 ms | 1,2 ms, 19 ms | 80% ditolak |
| sama, dengan 500 request cepat dan 500 bacaan per detik | request cepat: p99, terlama | 56 ms, 110 ms | 3,1 ms, 29 ms | |
| 20 klien pada ekspor itu, 64 koneksi pada bacaan Chirper | bacaan per detik | 1 276, 1 281 | 1 596, 1 591 | 92% ditolak |
| sama, 400 koneksi | bacaan per detik | 1 177, 1 187 | 1 087, 1 079 | 99% ditolak |
| 100 klien pada route 2 detik, 400 koneksi pada bacaan Chirper | request per detik | 1 740, 1 730 | 1 250, 1 344 | |
| 300 klien pada route 2 detik, 400 koneksi pada bacaan Chirper | request per detik | 1 771 sampai 1 845 | 1 276 sampai 1 307 | |

Yang perlu diketahui tentangnya:

- **Request yang tidak butuh database ikut menunggu selama pool sibuk dan
  punya antrean.** Antreannya satu, sesuai urutan kedatangan: worker tidak
  tahu apa yang akan dibutuhkan sebuah request sebelum handler-nya berjalan.
  Di samping 400 koneksi pada bacaan Chirper, 200 request per detik yang
  tidak menjalankan query butuh 206 ms (median) dengan `auto`, 197 ms dengan
  16, dan 2,5 ms tanpa batas, sedangkan bacaannya naik dari 1 252 ke 1 856
  per detik. Matikan batas untuk worker yang request tanpa query-nya harus
  tetap cepat saat database-nya berbeban penuh, atau layani request itu dari
  worker tersendiri.
- **Ekspor yang mulai bersamaan menahan yang lain sampai masing-masing
  mendapat 100 koneksi pertamanya**, satu untuk sebuah query atau untuk satu
  transaksi utuh. Itulah 62 dan 110 ms di atas, ketika
  20 ekspor mulai serempak tiap 3,4 sampai 4,1 detik. Dengan 40 ekspor, p99
  request cepat 166 ms dan yang terlama 286 ms (1,3 dan 15 ms tanpa batas).
  Penantian itu bertambah-tambah: di samping ekspor, handler lambat, dan
  halaman berat sekaligus, request cepat bisa mengantre lebih lama daripada
  di samping salah satunya saja.
- **Ekspor mendapat bagian pool yang lebih besar daripada tanpa batas.**
  Ekspor berjalan tanpa giliran dan meminta koneksi sesering yang
  dimauinya, sedangkan batas menjaga jumlah yang lain tetap kecil. Di samping
  64 koneksi pada bacaan Chirper, ekspor dari 20 klien selesai dalam 8,6 detik (median),
  17,2 tanpa batas, dan bacaannya turun seperlima. Pindahkan ekspor yang panjang
  ke queued job, yang worker-nya punya pool sendiri.
- **Halaman yang memakai lebih dari sekitar 100 koneksi hampir tidak
  mendapat manfaat**: handler-nya menyerahkan giliran sebelum selesai, sehingga
  banyak yang bekerja sekaligus, seperti tanpa batas.
- **Request yang lama melebihi kemampuan worker tetap berakhir dengan
  penolakan atau timeout**. Angka-angka ini diukur sebelum antrean yang terus
  memanjang menolak request, seperti yang kini terjadi dengan `auto` maupun
  dengan sebuah angka. Dengan
  3 500 bacaan Chirper per detik yang terus datang, worker menjawab 1 682 dan
  1 714 per detik dalam 1,6 detik (median), 1 093 dan 1 097 dalam 1,8 sampai
  1,9 detik tanpa batas, dan 1 707 dan 1 712 dalam 0,5 detik dengan 16.
  Dengan 400 per detik untuk halaman 60 query, 155 sampai 161 per detik
  terjawab dalam 10 detik yang ditunggu klien, 24 dan 25 tanpa batas, dan 228
  dan 232 dengan 16. Pakai sebuah angka, atau `HTTP_MAX_IN_FLIGHT`, bila
  penolakan yang cepat lebih berharga bagi Anda daripada jawaban yang
  terlambat.
- **Handler lambat di samping database yang sibuk membuat batas bergerak.**
  Pada dua baris terakhir batas datang dan pergi, karena handler lambat
  memenuhinya lalu antrean harus dimasukkan. Handler lambat itu pun ikut
  mengantre: median seluruh request-nya naik dari 2,0 ke 2,2 detik. Memori worker 53 sampai
  123 MiB, dan 64 sampai 92 MiB tanpa batas.
- **Beban yang datang bergelombang selalu mulai tanpa batas**, bila di
  antaranya worker tidak punya pekerjaan selama sedetik. Lima gelombang
  berisi 400 klien dengan dua request masing-masing, berselang 3 detik,
  punya median 103 sampai 190 ms, 87 sampai 173 ms dengan 16, dan 133 sampai
  287 ms tanpa batas.
- **Driver database buatan sendiri** harus memberi tahu kapan sebuah query
  menunggu koneksi (`ConnectionWaits`), seperti driver PostgreSQL dan MySQL.
  Tanpa itu `auto` melihat worker yang tidak pernah menunggu, dan tidak
  memasang batas.
- **Tiap worker menemukan batasnya sendiri**: di bawah supervisor nilainya
  bisa berbeda.

## Load shedding
<!-- sha256:f1e9513c45d8 -->

Tanpa batas, worker yang kelebihan beban menerima setiap koneksi yang
diberikan `dart:io` dan menjawabnya makin lama makin lambat, sampai semua
klien kena timeout sekaligus. Dua batas per worker menolak request seketika
sebagai gantinya, dengan `503 Service Unavailable`, `Retry-After` dan
body JSON, sebelum routing, middleware, atau request scope berjalan (dengan
satu pengecualian, yaitu [pool yang tidak memberi koneksi sama
sekali](#pool-yang-tidak-memberi-koneksi-sama-sekali)).
`Retry-After` bergantian 1, 2, atau 3 detik, sehingga klien yang ditolak
dalam detik yang sama tidak kembali serentak di satu detik berikutnya.
Request tanpa body mempertahankan koneksi keep-alive-nya, dan di `dart:io`
begitu pula request yang seluruh body-nya tiba bersama head-nya; bila
body-nya masih dalam perjalanan, koneksinya ditutup. Health probe (`/up`, `/up/ready`) tidak pernah ditolak,
sehingga worker yang sibuk tidak di-restart karena sibuk, begitu pula
`/metrics` bila dilayani (`METRICS_ENABLED`), sehingga penolakan tetap bisa
di-scrape selagi terjadi. Begitu pula broadcast yang dipublikasikan server
lain lewat API Reverb server ini (`POST /apps/{id}/events` dan
`/batch_events`): pengirimnya akan gagal karenanya.

`HTTP_MAX_QUEUE_DELAY` bernilai `500ms` di production (`APP_ENV=production`,
atau `APP_ENV` tidak di-set) bila tidak di-set atau kosong, dan mati di
tempat lain, sehingga debugger yang berhenti di breakpoint tidak menolak
request di belakangnya. `HTTP_MAX_IN_FLIGHT` mati kecuali di-set. Nilai
eksplisit selalu menang, di setiap environment: `HTTP_MAX_QUEUE_DELAY=0`
atau `off` (`serve --max-queue-delay=off`) mematikan batasnya, dan durasi
lain mana pun men-set-nya. Proyek yang dibuat dengan `dartisan new`
membiarkannya tidak di-set (`# HTTP_MAX_QUEUE_DELAY=500ms` yang dikomentari
di `.env.example`), sehingga default-nya berlaku. Kode yang membuat
`ServeOptions` dengan constructor-nya (test, `daravel_test`) tidak mendapat
batas kecuali menyebutkannya; default itu milik `ServeOptions.fromEnv`, yang
dipakai `serve`.

Apa yang dilakukan default ini, diukur dengan `bench/chirper-run` (API
Chirper dari Laravel di satu core dengan MySQL 8.4 dan pool berisi 10, di
belakang proxy gzip, k6 menaik dari 1 ke 600 request per detik selama 3
menit; dua run masing-masing dan run ketiga untuk default dengan aturan dua
interval, di mesin bersama). Worker jenuh di sekitar
260 request per detik, dan berjalan tanpa [batas
handler](#konkurensi-handler) (`HTTP_MAX_CONCURRENCY=0`). Selama 90 detik terakhir (300 sampai 600 yang
ditawarkan per detik):

| | tanpa batas (`HTTP_MAX_QUEUE_DELAY=0`) | default (500 ms) | `200ms` (satu run) |
| --- | --- | --- | --- |
| dijawab `200` per detik | 39, 46 | 213, 219, 225 | 219 |
| p50 / p99 jawaban itu, ms | 3 084 / 4 907, 3 015 / 4 940 | 1 246 / 1 974, 1 253 / 2 084, 1 386 / 2 187 | 630 / 1 344 |
| jawaban lain | timeout k6 (5 s) dan `502` dari proxy | hanya `503` | hanya `503` |
| memori tertinggi, MiB | 352, 355 | 189, 195, 206 | 74 |

Di bawah titik jenuh, run-run itu tidak berbeda (tidak ada penolakan, p99
28-31 ms, CPU 4,8-5,0 ms per request). Dengan burst 100 dan 200 request yang
dikirim sekaligus tiap 15 detik di atas 100 per detik (burst 200 butuh
sekitar 1,3 s untuk selesai), default tidak menolak satu pun; `200ms`
menolak 202 dan 172 request di dua run dengan burst 200. Batas yang lebih
rendah memberi jawaban lebih cepat saat kelebihan beban dan menolak lebih
awal saat burst: set bila itu pertukaran yang Anda inginkan.

- `HTTP_MAX_IN_FLIGHT=N` (`serve --max-in-flight=N`) membatasi request yang
  ditangani satu worker pada saat yang sama. Satu slot ditahan sampai
  respons tertulis dan `terminate()` (deferred work) selesai; WebSocket yang
  sudah di-upgrade menahan socket, bukan slot. Ini membatasi request yang
  *menunggu*: worker yang handler-nya menunggu PostgreSQL, Redis, atau
  layanan lain. Ia tidak melihat kerja sinkron: handler yang hanya menyentuh
  SQLite atau CPU selesai dalam satu putaran event loop, sehingga request
  kedua tidak pernah in-flight di sampingnya, seberapa pun panjang antrean
  di depan worker. [Engine native](#engine-http-native-eksperimental)
  menyerahkan banyak request dalam satu putaran: yang melebihi batas
  menunggu putaran berikutnya, dan ditolak jika saat itu masih sebanyak itu
  yang in-flight, atau jika ia sudah menunggu terlalu lama (butir
  berikutnya).
- `HTTP_MAX_QUEUE_DELAY=500ms` (`serve --max-queue-delay=500ms`) menolak
  request yang akan menunggu worker-nya lebih lama dari itu, kecuali dalam
  burst yang segera berlalu ([siapa yang ditolak](#burst-dan-badai)). Inilah
  batas yang bisa melihat pekerjaan yang berat di CPU atau SQLite, yang
  tidak terlihat oleh batas in-flight. Ia juga menolak selama query menunggu
  selama itu untuk koneksi database dari pool (PostgreSQL, MySQL, MariaDB),
  atau akan menunggu selama itu seandainya tidak ada yang ditahan di antrean
  oleh [`HTTP_MAX_CONCURRENCY=auto`](#membiarkan-worker-memilih-auto):
  worker yang handler-nya menunggu database menahan setiap request in-flight
  selagi menunggu salah satu dari `DB_POOL_SIZE` koneksi, dan event loop-nya
  tidak tertinggal, jadi antrean itu diukur di tempat ia terbentuk. Seperti
  CoDel, waktu tunggu dibaca per interval 100 ms (yang ditambahkan `auto`
  bukan waktu tunggu terukur dan punya [aturan
  sendiri](#antrean-yang-ditemui-request)). Pool punya antrean yang menetap
  bila waktu tunggu terpendek pun di atas batas pada dua interval
  berturut-turut, masing-masing dengan sedikitnya dua waktu tunggu. Satu
  query yang mendapat koneksinya lebih cepat berarti tidak ada antrean
  seperti itu. Begitu pula satu checkout lambat saja, misalnya koneksi yang
  harus dibuka ulang oleh pool: waktu tunggunya termasuk connect. Hanya
  waktu tunggu yang diukur driver ber-pool yang dihitung; SQLite tidak punya
  pool dan tidak melaporkannya. Di bawah sekitar 20 checkout per detik per
  worker, sinyal waktu tunggu pool tidak dipakai (satu interval butuh
  sedikitnya dua waktu tunggu); set `HTTP_MAX_IN_FLIGHT` untuk membatasi
  kasus itu; pool yang [tidak memberi koneksi sama
  sekali](#pool-yang-tidak-memberi-koneksi-sama-sekali) tetap terlihat
  tanpanya. Ukur efeknya di bawah beban Anda sendiri (skenario 12 di
  `bench/`). Di bawah supervisor, tiap worker mengukur loop dan pool-nya
  sendiri, dan dengan `APP_PROCESSES` tiap proses membaca setelan yang sama
  untuk worker-nya sendiri: batasnya per worker, tidak pernah dijumlahkan.

Worker berbagi port lewat `shared: true`, jadi kernel membagi *koneksi*,
bukan request, ke worker: satu worker bisa penuh saat yang lain masih lega,
dan server bisa menolak request sebelum seluruh
`APP_ISOLATES × HTTP_MAX_IN_FLIGHT` slot terpakai. Reverse proxy yang
membuka beberapa koneksi upstream meratakannya.

Satu worker memegang paling banyak satu request per koneksi keep-alive,
jadi antreannya paling panjang jumlah koneksinya dikali waktu satu request.
`HTTP_MAX_QUEUE_DELAY` hanya bisa menolak bila itu lebih lama dari
batasnya: bila worker melayani kurang dari sekitar jumlah koneksinya ÷
`HTTP_MAX_QUEUE_DELAY` request per detik (512 koneksi dan 50 ms: sekitar
10 000). Pada titik itu ia menjawab sekitar sebanyak itu per detik,
termasuk penolakan, dan beban di atasnya menunggu koneksi kosong di klien
atau proxy, tempat tidak ada batas worker yang melihatnya.

Tentukan nilainya dari load test (skenario 12 di `bench/` menjalankannya
dengan laju kedatangan tetap di atas kapasitas):
`HTTP_MAX_QUEUE_DELAY` adalah keterlambatan antrean yang rela Anda tambahkan
ke sebuah respons, dan `HTTP_MAX_IN_FLIGHT` sekitar 2–4× `DB_POOL_SIZE`
untuk worker yang mengakses database. `HTTP_MAX_QUEUE_DELAY` melihat baik
loop yang tertinggal maupun query yang menunggu koneksi dari pool, tanpa
penyesuaian ke pool atau hardware; batas in-flight juga membatasi request
yang menunggu hal lain (Redis, API HTTP). Penolakan dihitung di
`http_requests_shed_total{worker="..."}` pada `/metrics` (satu seri per
worker, seperti `http_requests_in_flight`) dan dicatat sebagai warning paling banyak sekali per detik,
menyebutkan batas yang tersentuh; penolakan yang terus-menerus berarti
server butuh lebih banyak isolate atau instance, bukan batas yang lebih
tinggi.

### Burst dan badai
<!-- sha256:ff3b3199e6d2 -->

Request yang datang lebih cepat daripada yang dijawab worker harus menunggu.
Pada sebuah burst itu segera berlalu, dan `503` hanya membuat kliennya datang
lagi. Pada sebuah badai yang datang lebih banyak daripada yang sementara itu
dijawab, dan semuanya akan menunggu makin lama. Karena itu
`HTTP_MAX_QUEUE_DELAY` membedakan keduanya dari berapa lama itu berlangsung:

- Selama antrean itu belum berlangsung tiga kali batasnya tanpa jeda (1,5 detik
  dengan default), tidak satu pun ditolak karenanya. Waktu tunggu yang kurang
  dari sepersepuluh batas (50 ms) terhitung jeda: di worker yang sibuk selalu
  ada yang menunggu beberapa milidetik.
- Sesudah itu, begitu ada yang harus menunggu lebih lama dari batas, siapa pun
  yang datang langsung diberi tahu: bila yang sudah mengantre akan butuh waktu
  lebih lama dari batas, ia mendapat `503`. Jadi yang dilayani sudah menunggu
  kira-kira selama batas itu, dan yang lain segera tahu bahwa mereka tidak
  dilayani. Siapa pun yang sudah mengantre tetap di sana, kecuali bila gilirannya
  baru tiba sesudah satu setengah kali batas. Semua ini berakhir bersama
  antreannya, atau dengan jeda seperti itu.

Lama menunggu sebuah request adalah keterlambatan worker saat membacanya,
ditambah waktu sejak itu. Keterlambatan itu diukur sebuah timer yang berdetak
tiap 5 ms, selama request ditangani dan beberapa detak sesudahnya, dan tidak
untuk stream yang sedang tidak menulis apa pun (server-sent events), sehingga
worker yang sepi tidak terbangun karenanya. Berapa lama sebuah koneksi menunggu
di kernel, karena yang datang sekaligus lebih banyak daripada yang diterima
worker dalam sesaat, tidak ada yang memberitahukannya.

Selama banyak request menunggu, worker memulainya segenggam demi segenggam,
sesuai urutan datangnya: sebanyak yang muat dalam sekitar 5 ms kerja, menurut
lama yang terakhir. Jadi health check, timer, atau balasan database menunggu
segenggam itu, bukan seluruh antrean. Di `dart:io` hal itu dimulai begitu worker
terlambat 50 ms, dan di engine native sejak request kesembilan yang dibacanya
sekaligus. Handler yang menghitung selama satu detik tetap menahan semuanya
selama satu detik itu.

Menolak pun butuh waktu. Klien yang meminta lagi begitu mendapat `503` (load
generator, sekumpulan worker, percobaan ulang tanpa jeda) mengambil waktu itu
dari mereka yang menunggu, dan bila jumlahnya cukup banyak, worker yang langsung
memberi tahu semuanya tidak akan mengerjakan apa pun selain itu. Karena itu
penolakan mendapat jatah dari waktu worker: seluruhnya selama request yang ada
makin banyak, dan makin sedikit, sampai seperenam, selama yang datang lagi
adalah yang itu-itu juga. Yang tidak muat dalam jatah itu diberi tahu kemudian,
sesuai urutan datangnya, dan sesudah satu setengah detik berapa pun jatahnya.

### Antrean yang ditemui request
<!-- sha256:99a197eabdcf -->

Di belakang [batas handler](#konkurensi-handler) request mengantre, dan saat
badai di antrean itulah waktunya habis. Ditolak atau tidaknya sebuah request
baru bergantung pada antrean yang ditemuinya sendiri: berapa request di
depannya, dikali lama satu giliran belakangan ini. Bila hasilnya lebih dari
`HTTP_MAX_QUEUE_DELAY`, request itu ditolak; request berikutnya, setelah
beberapa giliran kembali, boleh masuk. Jadi yang diterima menunggu kira-kira
selama batas itu, dan worker tetap sibuk.

Lama satu giliran hanya dibaca selagi semua giliran terpakai, dan dilupakan
begitu ada yang kosong. Jadi request yang menemukan handler kosong, atau tidak
ada siapa pun di depannya, tidak pernah ditolak karena badai atau detik lambat
sebelumnya. Bila tidak ada giliran yang kembali lebih lama daripada lama satu
giliran, lama menunggu request terdepan ikut dihitung.

Antrean yang panjang saja bukan badai. Sebuah burst dijawab satu demi satu,
dan klien berjumlah tetap yang masing-masing menunggu jawabannya tidak membuat
antrean lebih panjang daripada jumlah mereka. Karena itu antrean boleh menjadi
sepanjang ketika giliran pertama kembali: dengan sebuah angka, selama request
di dalamnya menunggu tidak lebih dari satu setengah kali batas; dengan `auto`,
berapa pun lamanya. Saat badai, request lain datang di atasnya dan menemukan
antrean yang lebih panjang daripada itu: request itu ditolak, dan masing-masing
mengurangi jatah tadi satu tempat, sampai antrean tidak lebih panjang daripada
yang dibolehkan batas. Begitu jatahnya habis, request yang sudah menunggu
gilirannya satu setengah kali `HTTP_MAX_QUEUE_DELAY` juga mendapat `503`.
Handler-nya belum berjalan. Sebelum itu, siapa pun yang sudah mengantre tetap
di sana, dan semua ini berakhir bersama antreannya, begitu tidak ada lagi yang
mengantre.

### Pool yang tidak memberi koneksi sama sekali
<!-- sha256:e78daf70e3ab -->

Database yang membeku, atau begitu lambat sampai semua koneksi pool
terpakai, tidak memberi waktu tunggu yang bisa diukur: tidak ada yang mendapat
koneksi. Karena itu antrean ke pool pun dihitung. Bila antrean itu sudah ada
200 ms lebih lama dari `HTTP_MAX_QUEUE_DELAY`, yang menunggu sedikitnya
sebanyak koneksi pool, dan satu request lagi akan menunggu selama itu juga
menurut koneksi yang diberikan sejak itu, sebuah request ditolak saat
meminta koneksi pertamanya, dengan `503` dan `Retry-After` yang sama: halaman
yang tidak membutuhkan database tetap dilayani, begitu pula health check.
Penolakan itu datang dari handler (`PoolExhaustedException`, seperti setelah
`DB_CONNECT_TIMEOUT`, hanya lebih cepat), sehingga tercatat sebagai error di
`http_requests_total` dan tidak di `http_requests_shed_total`. Request yang
sudah menunggu sejak awal tetap menunggu selama `DB_CONNECT_TIMEOUT` (10 s),
atau dengan `HTTP_CANCEL_ON_TIMEOUT=enforce` sampai timeout-nya sendiri; saat
itu mereka keluar dari antrean pool, untuk yang jawabannya masih ditunggu.
Itu berakhir ketika koneksi kembali cukup cepat untuk antrean yang ada, dan
seketika bila tidak ada lagi yang menunggu.

Laporan lambat milik satu pengguna bukan keadaan itu, selama request-nya
masih berjalan. Sebuah request ditolak hanya bila koneksinya dipegang oleh request yang berbeda-beda: bila satu request mendapat lebih dari
separuh koneksi yang terakhir diberikan, seperti sebuah ekspor atau halaman
yang menjalankan query-nya bersamaan, yang lain menunggunya dan tidak ditolak.
Pool dengan satu koneksi (`DB_POOL_SIZE=1`) tidak bisa membedakan keduanya,
dan tidak menolak siapa pun karenanya.

### Yang tetap menjadi tugas proxy
<!-- sha256:4dc4a8b03ad8 -->

Server menerima sampai 4096 koneksi mendahului yang dibacanya (`backlog`
port-nya; Linux membatasinya pada `net.core.somaxconn`, 4096 sejak Linux 5.4
dan 128 sebelumnya: naikkan di sana; macOS pada `kern.ipc.somaxconn`, 128;
Windows memendekkannya tanpa memberi tahu menjadi berapa, dan menolak yang
datang saat antreannya penuh). Itu cukup agar penolakan sampai ke semua klien
dalam badai lima kali kemampuan satu worker, kecuali di `dart:io` bila tiap
request datang lewat koneksinya sendiri. Yang tidak bisa dilakukan server untuk
Anda:

- **Penolakan itu murah, bukan gratis.** Sebanyak inilah request per detik yang
  masih dijawab satu worker di satu core dengan `200` dalam badai dua, lima, dan
  sepuluh kali kemampuannya. Handler-nya menghitung selama 1 ms, jadi 1 000
  berarti seluruh waktunya (diukur selama 5 detik di satu sampai tiga mesin
  GitHub):

  | | dua kali | lima kali | sepuluh kali |
  | --- | --- | --- | --- |
  | engine native, koneksi tetap terbuka | 940 | 870–930 | 760–830 |
  | engine native, tiap kali koneksi baru | 850 | 660 | 350 |
  | engine native, di belakang nginx | tidak diukur | 850 | 630 |
  | `dart:io`, koneksi tetap terbuka | 810 | 560–810 | 200–560 |
  | `dart:io`, tiap kali koneksi baru | 470 | 310 | 340 |
  | `dart:io`, di belakang nginx | tidak diukur | 430–720 | 230–400 |

  Dengan handler 5 ms jumlahnya 90 % atau lebih dari kemampuannya, dan di
  `dart:io` dengan koneksi baru tiap kali 88, 75, dan 61 %. Batasi laju tiap
  klien di proxy (`limit_req` di nginx, modul rate limit di Caddy): yang
  ditolak di sana tidak membebani aplikasi sama sekali.
- **Koneksi.** Tidak ada yang membatasi jumlah koneksi yang terbuka (engine
  native bisa, dengan `HTTP_NATIVE_MAX_CONNECTIONS`), dan masing-masing memakai
  memori dan satu file terbuka. Batasi di proxy (`limit_conn` di nginx), dan
  biarkan proxy mempertahankan koneksinya sendiri ke server (`keepalive`):
  dengan begitu badai koneksi baru berhenti di proxy.
- **Koneksi baru.** Bagi worker, koneksi baru lebih mahal daripada request di
  dalamnya. Proxy dengan `keepalive` hanya sedikit mengirimnya, selama request
  yang menunggu di server tidak lebih banyak daripada koneksi yang disimpannya
  (`keepalive 256` dalam badai di atas). Di `dart:io` worker menerimanya sedikit
  demi sedikit, di sela request-nya. Yang datang lebih cepat menunggu di kernel,
  tempat server tidak melihatnya dan tidak menolak siapa pun ([Burst dan
  badai](#burst-dan-badai)): dengan koneksi baru untuk tiap request, satu dari
  lima klien tidak mendapat jawaban dalam 5 detik pada badai lima dan sepuluh
  kali kemampuannya. Pada koneksi yang tetap terbuka dan di belakang nginx
  semuanya mendapat jawaban pada lima kali kemampuannya, dan pada sepuluh kali
  sampai satu dari delapan dan sampai satu dari tiga tidak. Di engine native
  kurang dari satu di antara seribu.

## Shutdown yang rapi dan deploy bergilir
<!-- sha256:126f1c4975ae -->

Saat menerima `SIGTERM` (atau `Application.restart`, `reverb:restart`),
server menguras koneksinya dengan urutan berikut:

1. `/up` dan `/up/ready` menjawab `503`, sehingga load balancer atau
   platform berhenti mengirim trafik baru ke sini.
2. Server menerima koneksi yang sudah menunggu di kernel, paling lama dua
   detik (separuh `SHUTDOWN_TIMEOUT` bila itu lebih singkat), lalu berhenti
   menerima. Satu worker menerima sampai 8.192 koneksi, dan tidak lebih dari
   file yang masih bisa dibuka: seperempat batasnya (`ulimit -n`) tetap
   kosong untuk aplikasi. Sisanya di-reset. Saat badai jumlahnya bisa ribuan
   request. Yang datang paling awal dilayani, selama server masih sanggup dan
   separuh waktu yang tersisa belum lewat. Begitu server harus menolak satu
   request karena `HTTP_MAX_QUEUE_DELAY` (selain yang datang di belakang
   terlalu banyak request lain), atau separuh waktu itu habis, atau sisa
   waktunya tinggal cukup untuk menolak yang lain (diperkirakan dari lamanya
   menerima koneksi mereka dan dari keterlambatan event loop), tidak ada lagi
   yang mulai dikerjakan: semua sisanya langsung mendapat `503` dengan
   `Retry-After`, juga bila sebagian sebenarnya masih bisa dilayani
   kemudian. Koneksi yang baru saja diterima dan request-nya
   masih dalam perjalanan tetap dipertahankan dan dijawab, paling lama
   `ServeOptions.drainGrace` (bawaan 250 ms, dibatasi `SHUTDOWN_TIMEOUT`).
   Request yang sudah tiba saat itu tetap dibaca dan dijawab, juga di mesin
   yang sedang terlambat karena beban. Bila jumlahnya melebihi waktu yang ada,
   request yang masih menunggu event loop saat separuh waktu setelah
   `drainGrace` sudah lewat juga mendapat `503`. Request yang sudah menunggu
   handler ([`HTTP_MAX_CONCURRENCY`](#konkurensi-handler)) tidak ditolak karena
   itu: ia masih bisa dimulai sampai `SHUTDOWN_TIMEOUT` habis.
3. Selama drain, setiap respons membawa `Connection: close`, sehingga
   klien keep-alive membuka koneksi berikutnya di tempat lain, bukan
   mengirimnya lewat koneksi yang akan ditutup.
4. Request yang sedang berjalan diselesaikan dalam `SHUTDOWN_TIMEOUT`;
   WebSocket yang terbuka diberi tahu bahwa server akan berhenti (untuk
   server Pusher, tersebar dalam `REVERB_DRAIN_SPREAD`).
5. Setelah `SHUTDOWN_TIMEOUT` habis, koneksi yang tersisa ditutup. Request
   yang saat itu masih menunggu handler
   ([`HTTP_MAX_CONCURRENCY`](#konkurensi-handler)) tidak lagi dikerjakan.

Saat `SIGTERM`, proses berakhir setelah request terakhir yang sedang
berjalan dijawab dan embedded worker berhenti, keduanya dalam
`SHUTDOWN_TIMEOUT`, jadi sebuah deploy bisa menunggu selama itu untuk satu
request atau job yang lambat (di bawah supervisor, `Application.restart`
hanya mengganti worker HTTP yang memintanya): jaga stop timeout platform tetap di atasnya (lihat
[Operasional](operations.md#graceful-shutdown)).

`SIGTERM` yang datang saat server masih boot membiarkan provider yang
sedang boot selesai dulu, lalu melepas provider sebelumnya seperti pada
penghentian biasa, dan proses berakhir dengan exit code 0. Boot yang
menggantung juga diberi waktu `SHUTDOWN_TIMEOUT`; setelah itu proses keluar
dengan sebuah peringatan. Sinyal kedua langsung mengakhiri proses.

Di Linux `SIGHUP` menghentikan server dengan cara yang sama: proses
menerimanya ketika terminalnya hilang. Server yang dijalankan agar hidup lebih
lama dari terminalnya (`nohup`) terus berjalan, dan dengan `APP_PROCESSES` di
atas 1 atau `SERVER_SWAP=true` sinyal itu adalah
[swap](#berganti-ke-rilis-baru). Di macOS sinyal itu langsung mengakhiri proses.

Exit code sebuah penghentian adalah 0, juga bila `SHUTDOWN_TIMEOUT` yang
mengakhirinya. Nilainya 1 bila sebuah worker isolate crash saat drain (baris di
bawah menyebutnya di `missing_workers`), atau bila sebuah proses dari
`APP_PROCESSES` berakhir dengan galatnya sendiri: siapa pun yang menghentikan
server jadi tahu bahwa penghentiannya tidak bersih. systemd lalu menampilkan
unit itu sebagai failed, dan tidak menjalankannya lagi setelah `systemctl stop`.

Dengan `SHUTDOWN_REPORT_FORCED=true` (bawaannya mati, sejak 1.36.0) nilainya 13
bila ada request atau job yang diputus karena `SHUTDOWN_TIMEOUT` habis: koneksi
yang di baris di bawah dihitung hilang pada penghentian yang kehabisan waktu,
worker, worker tertanam, atau proses yang terpaksa di-kill, proses yang diakhiri
pihak lain dengan sinyal (sistem yang kehabisan memori), proses yang sedang
digantikan sebuah swap lalu crash, atau task terjadwal yang ditinggalkan
scheduler. Dengan `APP_PROCESSES` atau `SERVER_SWAP`, itulah kode supervisor
bila salah satu prosesnya berakhir begitu saat server dihentikan. Penghentian
yang bersih tetap 0, crash tetap 1, dan batas memori tetap 12; sinyal kedua
mengakhiri server seperti sebelumnya, dan drain sebuah swap tidak dihitung,
karena servernya terus berjalan. Job yang diakhiri Horizon sendiri pada batas
waktunya tidak terlihat di sini.

systemd juga menganggap 13 sebagai kegagalan: unit tampil sebagai failed setelah
dihentikan, dan `Restart=on-failure` menjalankan lagi server yang dihentikan
oleh sesuatu selain systemd. `SuccessExitStatus=13` di unit membuatnya kembali
dianggap akhir yang bersih; `systemctl show -p ExecMainStatus api` tetap menyebut
kodenya, sampai start berikutnya.

Koneksi yang dibuat tepat saat socket pendengar ditutup akan di-reset, dan
yang datang sesudahnya ditolak. Karena itu arahkan health check load balancer ke `/up/ready` dan
beri waktu untuk mengeluarkan server dari rotasi sebelum sinyal dikirim
(Kubernetes: `preStop` dengan jeda singkat; systemd dan Caddy: active
health check milik Caddy). Server berbicara HTTP biasa; TLS diakhiri di
depannya.

### Nasib setiap koneksi
<!-- sha256:b7f042df8ffa -->

Di akhir penghentian, server menulis satu baris log yang mempertanggungjawabkan
setiap koneksi, dengan angkanya di field:

```text
Server stopped: open 812, accepted 96: answered 604, refused 41, lost 3
```

```json
{"engine": "io", "elapsed_ms": 1840, "timed_out": false,
 "open": 812, "accepted": 96,
 "answered": 604, "refused": 41, "idle_closed": 230, "never_used": 18,
 "gone": 9, "upgraded": 3,
 "dropped_waiting": 0, "dropped_unread": 3, "dropped_handling": 0,
 "write_failed": 0, "unresolved": 0,
 "workers": 4, "missing_workers": []}
```

Levelnya `info` bila tidak ada yang hilang, dan `warning` bila ada. Dengan
beberapa isolate, supervisor menulisnya untuk semuanya sekaligus; dengan
[beberapa proses](#beberapa-proses), tiap proses menulis barisnya
sendiri. Worker yang di-restart sendirian (rolling restart, `reverb:restart`)
punya barisnya sendiri, `Worker 1 stopped: …`.

`open` adalah jumlah koneksi yang terbuka saat penghentian dimulai, `accepted`
jumlah yang diterima sesudahnya. Setiap koneksi berakhir sebagai tepat satu
dari yang berikut, menurut request terakhirnya. Jadi di `dart:io`, keduanya
bila dijumlahkan sama dengan jumlah sisanya:

| Field | Koneksinya | Hilang? |
|---|---|---|
| `answered` | menerima jawaban terakhirnya secara utuh, apa pun statusnya | tidak |
| `refused` | menerima `503` dengan `Retry-After` dari server sendiri, secara utuh | tidak |
| `idle_closed` | pernah dipakai, dan sedang menunggu request berikutnya | tidak |
| `never_used` | dibuka lebih dulu, seperti yang dilakukan browser dan proxy, dan tidak pernah dikirimi apa-apa | tidak |
| `gone` | diakhiri oleh klien, atau mengirim sesuatu yang bukan HTTP | tidak |
| `upgraded` | sudah menjadi WebSocket | tidak |
| `dropped_waiting` | sudah diterima, lalu ditutup sebelum server mulai membacanya | ya |
| `dropped_unread` | ditutup sebelum server mengambil request-nya: baru sebagian yang tiba, atau menunggu di belakang jawaban yang tidak menyebut dirinya yang terakhir, atau belum ada apa-apa dan server tidak sempat memeriksanya | mungkin |
| `dropped_handling` | ditutup saat request-nya sedang dikerjakan, atau menunggu handler | ya |
| `write_failed` | ditutup di tengah jawabannya: waktunya habis, kliennya pergi, atau body-nya gagal | ya |
| `unresolved` | masih terbuka saat server berakhir, dan akhirnya tidak diketahui | mungkin |

`timed_out` berarti penghentian itu diakhiri oleh `SHUTDOWN_TIMEOUT`.
`missing_workers` menyebut worker yang sempat melayani tetapi tidak pernah
melapor: worker itu dimatikan paksa dua detik setelah `SHUTDOWN_TIMEOUT`, atau
crash, sebelum servernya berhenti. Angka di baris itu lalu hanya milik worker
yang lain.

Yang perlu dilakukan bila ada yang hilang:

- **`dropped_handling`.** Handler berjalan lebih lama daripada waktu yang
  tersedia. Naikkan `SHUTDOWN_TIMEOUT` (beserta stop timeout platform), atau
  pindahkan pekerjaan yang lambat ke [antrean](background.md#queue). Handler tetap
  berjalan setelah koneksinya ditutup, jadi pekerjaannya mungkin selesai
  walaupun klien melihat error. Pada penghentian paksa, memang inilah yang
  diminta.
- **`dropped_waiting`.** Yang terhubung lebih banyak daripada yang sanggup
  diterima selama penghentian, atau penghentiannya dipaksa; di engine native
  juga bila sistem tidak mau mengawasi socket lagi untuk user ini
  (`fs.epoll.max_user_watches`). Keluarkan server
  dari rotasi sebelum sinyal dikirim (`SHUTDOWN_DRAIN_DELAY`, jeda `preStop`),
  dan naikkan `SHUTDOWN_TIMEOUT`.
- **`dropped_unread`.** Request yang baru sebagian, request yang dikirim klien
  selagi masih menerima jawaban dari sebelum penghentian, atau koneksi yang mungkin
  punya request yang sedang menunggu: penghentian yang dipaksa, kehabisan
  waktu, atau tanpa `ServeOptions.drainGrace` menutupnya tanpa memeriksa, dan
  yang handler-nya menghitung tanpa jeda tidak bisa memastikannya. Beri waktu
  yang cukup dan pertahankan grace itu. Bila selalu ada beberapa padahal
  bukan karena itu, ada klien yang mengirim request sepotong-sepotong dan
  tidak pernah menyelesaikannya.
- **`write_failed`.** Bersama `timed_out`: klien yang membaca terlalu lambat,
  atau stream yang tidak berakhir sendiri. Naikkan `SHUTDOWN_TIMEOUT`, atau
  akhiri stream itu saat server berhenti. Tanpa `timed_out`: klien yang pergi,
  klien yang selama satu detik tidak mengambil apa pun dari penolakan atau dari
  jawaban atas body yang masih dikirimnya, atau body yang sumbernya gagal, yang
  punya warning sendiri.
- **`missing_workers`.** Cari `Killing worker` atau `exited unexpectedly` di
  atas baris itu. Worker yang dimatikan paksa tanpa melapor sedang terblokir,
  biasanya oleh handler yang menghitung tanpa jeda. Worker yang tertahan oleh
  sesuatu yang dibiarkan terbuka oleh aplikasi, atau oleh statement yang tidak
  pernah dijawab, sudah melapor.
- **`unresolved`.** Pada engine native biasanya penolakan yang masih dalam
  perjalanan saat proses berakhir: beri waktu lebih lama bila jumlahnya banyak.
  Pada `dart:io` server menunggu penolakan itu, paling lama satu detik.

Ada tiga hal yang tidak bisa diketahui baris ini. Request yang tiba tepat saat
koneksinya ditutup sebagai `idle_closed` atau `never_used` tidak terlihat;
klien mengulangi sendiri request seperti itu bila aman. (Di `dart:io` hanya
Linux yang memberi tahu apa yang belum dibaca di dalam sistem. Di sistem lain,
request yang tiba selagi sebuah jawaban dikirim juga bisa terlewat, begitu pula
request di koneksi yang dihitung menganggur saat penghentian dipaksa.) Sebuah jawaban dihitung begitu
sistem operasi memegang seluruhnya; apakah klien membacanya, hanya klien yang
tahu. Dan koneksi yang masih menunggu di kernel saat port ditutup tidak pernah
diterima, jadi tidak masuk ke angka mana pun.

Di [engine native](#engine-http-native-eksperimental) isinya bergantung pada
library-nya, dan baris itu menulis `"unknown"` alih-alih menebak. Core milik
Daravel memberi semuanya, dan memeriksa tiap koneksi saat menutupnya: di sana
hanya koneksi yang masih berisi sesuatu yang menjadi `dropped_unread`, juga
pada penghentian paksa. Yang ditolak core itu sendiri (`400`, `408`, `431`)
masuk ke `answered`, begitu pula `503` dari sebelum penghentian yang masih
dikirim saat penghentian dimulai. `relic` memberi `answered`, `refused`, dan
`upgraded`, serta `dropped_handling` hanya bila nilainya 0 dan penghentiannya
selesai sendiri tepat waktu. Pada `relic` sebuah jawaban dihitung saat
library-nya sudah menerima seluruhnya, jadi jawaban yang masih dikirim ketika
waktunya habis masuk ke `answered` dan juga ke `unresolved`. Yang ditolak
library itu sendiri tidak masuk ke angka mana pun.

Pada `relic`, baris itu berakhir dengan `lost unknown` bila tidak ada
kehilangan yang diketahui: `info` di sana tidak berarti tidak ada yang hilang.
`warning` di sana juga berarti mungkin ada request yang terputus dan jumlahnya
tidak diketahui. Bila core native itu sendiri gagal selama penghentian lalu
memulai ulang, yang dicatatnya di log, koneksinya sudah hilang: baris itu
menjadi `warning` dan menulis `unknown` untuk semuanya, kecuali mungkin `open`.

## Engine HTTP native (eksperimental)
<!-- sha256:167398ac1455 -->

Daravel melayani HTTP dengan `dart:io`. Mulai 1.31, package `daravel_native`
menambahkan engine kedua, masih eksperimental: sebuah library native menerima
koneksi, mem-parse HTTP/1.1, dan menulis respons dengan kode native, bukan
dengan `dart:io` ([isinya](#isi-package-ini)). Routing, middleware, scope
request, batas body dan header, serta access log tetap milik Daravel.
`dart:io` tetap menjadi bawaan, dan engine ini bisa berubah di rilis minor
selama masih eksperimental.

Satu setelan sudah cukup: `DARAVEL_ENGINE=native`. Mulai 1.33 library native-nya
adalah [core milik Daravel sendiri](#core-milik-daravel-sendiri) bila build-nya
punya library itu, dan `relic_native` selain itu.

**Jalankan engine ini hanya di belakang reverse proxy yang membingkai ulang
body request** (nginx dengan `proxy_request_buffering on`, nilai bawaannya;
Caddy; HAProxy), jangan pernah dengan klien yang terhubung langsung.
Pembingkaian (framing) request oleh library native itu berbeda dari `dart:io`
dengan cara yang belum tentu sama dengan proxy di depannya: engine ini menolak
yang bisa dikenalinya (lihat di bawah), tetapi proxy yang meneruskan byte
request apa adanya masih bisa membaca sebuah request secara berbeda dari
engine ini.

`dartisan install native` menambahkan package-nya dan mendaftarkannya; secara
manual:

```yaml
# pubspec.yaml
dependencies:
  daravel_native: ^1.31.0
```

```dart
Application createApp() => Application.configure(basePath: '.')
    .withNativeEngine() // dari package:daravel_native
    .withRouting(api: apiRoutes)
    .create();
```

```bash
dart run bin/dartisan.dart build      # dart build cli: membundel library-nya
DARAVEL_ENGINE=native build/server/bundle/bin/server
```

`DARAVEL_ENGINE` menerima `io` (atau kosong) untuk `dart:io` dan `native`
untuk engine ini. Dengan `native`, query baca pendek juga berbagi koneksi
database saat semua koneksi di pool terpakai
([Database](database.md#query-baca-pendek-yang-berbagi-koneksi)). Nilai lain, dan `native` di aplikasi yang tidak memanggil
`withNativeEngine()`, menghentikan start dengan error yang menyebut nilai yang
sah. Baris pertama server menyebut engine yang melayani: `Daravel server
listening on http://0.0.0.0:8000 (native engine, experimental)`. Selama
`HTTP_NATIVE_BACKEND` tidak diisi, baris berikutnya menyebut library yang
dipakai engine itu dan alasannya. Build dengan
`dart build cli` (`dartisan build`) atau jalankan dengan `dart run`; `dart
compile exe` menolak package yang punya build hook, dan package ini punya.
Bila library-nya `relic_native`, server melayani dengan `dart:io`, setelah satu
peringatan yang menyebut alasannya, jika:

- platformnya tidak punya library: yang tersedia adalah untuk Linux (glibc
  2.28 atau lebih baru; di arm64 Dart sendiri butuh 2.34), macOS, dan Windows,
  masing-masing di x64 dan arm64.
  Alpine (musl) dan glibc yang lebih lama ditolak sebelum library dimuat; di
  target lain (32-bit, sistem operasi lain) library-nya gagal dimuat, dan
  kegagalan itu ditangkap;
- CPU-nya tidak punya instruksi yang dipakai saat library dikompilasi: di
  Linux diperiksa dari `/proc/cpuinfo`, x86-64-v2 dengan AES, PCLMUL, dan AVX
  di x64, AES dan SHA2 di arm64; di macOS x64, `hw.optional.avx1_0` dan
  `hw.optional.aes` (`sysctlbyname`), sehingga build x64 di bawah Rosetta 2
  tanpa AVX beralih ke `dart:io`; di Windows, AVX di x64 dan ekstensi crypto
  ARMv8 di arm64 (`IsProcessorFeaturePresent`). Pemeriksaan AVX butuh Windows
  10 2004 atau yang lebih baru; Windows yang lebih lama (termasuk Windows
  Server 2016 dan 2019) beralih ke `dart:io`. Windows tidak punya fitur untuk
  AES atau PCLMUL, sehingga CPU dengan AVX tetapi tanpa AES-NI (sebagian Core
  i3 generasi Sandy Bridge dan Ivy Bridge) lolos pemeriksaan, lalu library-nya
  menghentikan proses dengan illegal instruction: di CPU seperti itu, set
  `DARAVEL_ENGINE=io`. `dartisan doctor` menyebut di bagian "Native" apakah
  library-nya bisa dimuat di mesin ini dan engine mana yang akan dipakai
  aplikasi.

Di server yang beralih ke `dart:io`, `dartisan doctor` mencetak:

```text
[note] Native: daravel_native 1.31.0 does not run on this machine
         glibc 2.17 is older than 2.28, which the native engine needs.
         Library: relic_native >=2.1.1 <2.2.0 (linux_x64, glibc 2.17). Experimental.
[note] Native: HTTP is served by dart:io, not by the native engine
         DARAVEL_ENGINE=native is set, and the server falls back for the reason above.
```

Peralihan itu hanya catatan: `doctor --production` tidak gagal karenanya.
Jalankan di mesin yang melayani, di dalam build bundle: mesin yang mem-build
bisa punya library C atau CPU yang berbeda.

Dengan `relic`, isolate dari `APP_ISOLATES` (sampai 1024) berbagi satu server
native di port itu. Server itu tidak diberi tahu ketika sebuah isolate berakhir tanpa
menutupnya (`OutOfMemoryError`, stack overflow, worker yang dimatikan karena
event loop-nya macet): ia terus memberi worker yang hilang itu jatah koneksi
baru, yang tidak dijawab siapa pun. Karena itu server yang kehilangan worker
di `relic` mencatatnya di level `error`, men-drain worker lainnya, lalu
berakhir dengan exit code 1, sedangkan di `dart:io` dan di
[core milik Daravel sendiri](#core-milik-daravel-sendiri) supervisor hanya
mengganti worker itu. Jalankan di bawah sesuatu yang menyalakannya lagi setelah gagal:
`Restart=on-failure` di systemd (atau `always`, seperti di unit-unit di
bawah), `--restart on-failure` atau `unless-stopped` di Docker (`restart:` di
Compose), `restartPolicy: Always` di Kubernetes, atau `APP_PROCESSES`. Tanpa
itu, server tetap mati. Sampai server hidup lagi, setiap koneksi ditolak:
`APP_PROCESSES=2` menjaga satu proses tetap melayani sementara itu
([Akibat isolate yang hilang](#akibat-isolate-yang-hilang)).

| Variabel | Bawaan | |
|---|---|---|
| `HTTP_NATIVE_BACKEND` | tidak diisi | Library native-nya: `core` adalah [milik Daravel sendiri](#core-milik-daravel-sendiri), `relic` adalah `relic_native`. Bila tidak diisi, yang dipakai adalah `core` kalau build-nya punya library itu, dan `relic` selain itu. |
| `HTTP_NATIVE_CHUNKED_BODIES` | `false` | Hanya untuk `relic`. Menerima body request dengan transfer coding chunked. Jika mati, request seperti itu dijawab `411 Length Required` dan koneksinya ditutup. Nyalakan hanya di belakang proxy yang membingkai ulang body request (di atas), jangan pernah dengan akses klien langsung. |
| `HTTP_NATIVE_INLINE_BODY` | `1048576` | Body request terbesar yang dibaca sebelum request sampai ke route (tidak pernah lebih dari `HTTP_MAX_BODY`); `0` mengalirkan setiap body ke route. `core` hanya membaca lebih dulu apa yang tiba bersama head-nya, dan mengalirkan sisa body-nya. |
| `HTTP_NATIVE_MAX_CONNECTIONS` | `0` | Jumlah koneksi terbanyak yang dibuka engine ini sekaligus: dengan `relic` untuk seluruh proses, dengan `core` untuk tiap isolate dari `APP_ISOLATES`. `0` berarti tanpa batas. |
| `HTTP_NATIVE_SEND_TIMEOUT` | tidak diisi | Hanya untuk `core`. Berapa lama, dalam detik, klien boleh tidak mengambil apa pun dari jawabannya sebelum diputus. `0` = tanpa batas. Bila tidak diisi, yang berlaku `HTTP_SEND_TIMEOUT` (300 detik), seperti pada `dart:io`. |

Tidak dilayani dengan `relic`:

- WebSocket (core melayaninya): handshake WebSocket dijawab `501`, dengan satu peringatan.
  Layani route WebSocket (`router.ws`) dengan `DARAVEL_ENGINE=io`.
  `dartisan reverb:start` melayani dengan `dart:io`, apa pun isi
  `DARAVEL_ENGINE`.
- `ServerEngine.acceptedConnections` tetap 0.

Library `relic` menulis barisnya sendiri ke stderr, sebagai teks biasa dan
tidak lewat log Daravel: `warning(zio): unexpected error: .PIPE (32) - please
file a bug report: ...` untuk sebagian klien yang memutus koneksinya. Baris
itu bukan kesalahan aplikasi, dan tidak ada setting yang mematikannya. Dalam
satu uji dengan 12 klien per detik yang memutus koneksi, tertulis sekitar
3.000 baris per jam, jadi batasi log itu. Di systemd 253 atau yang lebih baru,
`LogFilterPatterns=~^warning[(]zio[)]:` di bagian `[Service]` pada unit
membuang hanya baris-baris ini; di versi yang lebih lama, `SystemMaxUse=` di
`journald.conf` membatasi seluruh journal. Dengan driver `json-file` milik
Docker, yang secara bawaan menyimpan semuanya, pasang
`--log-opt max-size=10m --log-opt max-file=3` (`logging:` di Compose).

Di engine ini heap Dart sebuah server di bawah beban tetap bisa naik selama
sekitar setengah jam setelah start, sampai full collection pertamanya, lalu
tetap rata: itu bukan memory leak. Dalam uji dua jam dengan dua isolate per
proses, heap naik dari 42 ke 71 MB dalam 35 menit, lalu kembali ke 42 MB dan
bertahan di sana.

Di container dengan batas memori kecil, jalankan server di engine ini dengan
`MALLOC_ARENA_MAX=1` di environment prosesnya (bukan di `.env`: glibc membacanya
saat start). Thread library native lalu berbagi satu arena glibc, bukan empat
atau lebih yang diminta Daravel. Pada beban
sedang, 505 request/s, server terukur sama cepatnya dengan tanpa pengaturan itu;
pada beban penuh, saat thread akan saling menunggu, belum diukur.

### Yang dihemat
<!-- sha256:ddc9f31d6f5f -->

Diukur dengan `relic`. Waktu CPU proses server per request, untuk build AOT
yang sama di kedua engine. Halamannya adalah timeline sebuah aplikasi contoh
(Eloquent dengan relasi, JSON); baris terakhir adalah route yang hanya mengembalikan body
JSON pendek. Kolom `dart:io` berisi median, kolom lainnya berisi median
selisih tiap pasangan beserta interval 95%-nya. "A/A" adalah `dart:io` yang
diukur terhadap dirinya sendiri, jadi kolom itu menunjukkan besarnya noise:

| Route | Request bersamaan | `dart:io` | A/A | native |
|---|---|---|---|---|
| Halaman, MySQL | 16 | 557 µs | +0,8% (-0,6 s.d. +1,4) | -10,9% (-12,7 s.d. -9,7) |
| Halaman, PostgreSQL | 16 | 871 µs | +0,3% (-1,6 s.d. +2,0) | -4,3% (-6,2 s.d. -3,2) |
| Halaman, MySQL | 1 | 678 µs | +2,3% (-2,3 s.d. +5,5) | -0,1% (-1,9 s.d. +4,5) |
| JSON pendek, tanpa database | 16 | 77 µs | -1,5% (-2,6 s.d. +0,9) | -57,9% (-59,0 s.d. -56,7) |

Engine ini menghemat sekitar 40 sampai 60 µs per request di bawah beban, dan
tidak ada penghematan yang terukur ketika request datang satu per satu. Itu
besar untuk route yang hampir tidak mengerjakan apa pun, dan kecil untuk
halaman yang meng-query database: ukur aplikasi Anda sendiri sebelum
memilihnya. Diukur pada Desember 2026 dengan library native versi 2.1.1 dan
Dart 3.14.2 di Linux x64, satu isolate di satu core, koneksi keep-alive tanpa
proxy, 30 sampai 40 pasangan yang diselang-seling, di mesin yang juga
mengerjakan hal lain. Latensi dan platform lain tidak diukur.

### Perbedaan dengan dart:io
<!-- sha256:0c8aae125fa0 -->

Ini daftar untuk `relic`; daftar untuk core ada
[di bawah](#core-milik-daravel-sendiri). Aplikasi yang sama memberi respons yang
sama di kedua engine, dan yang
dikerjakan Daravel di sekitar sebuah request berlaku di keduanya: pembatalan
pekerjaannya saat timeout (`HTTP_CANCEL_ON_TIMEOUT=enforce`), route idempoten,
batas memori, dan pertukaran lewat `SIGHUP` pada `APP_PROCESSES` (dengan satu
celah, lihat "Start" di bawah). Berikut perbedaannya di jaringan, sebagaimana ditemukan oleh test di
`packages/daravel_native` dan oleh uji coba terhadap kedua engine:

- **Framing request.** Request yang transfer coding-nya tidak diakhiri
  `chunked`, menyebut `chunked` dua kali, atau datang bersama
  `Content-Length` atau di HTTP/1.0, serta `Content-Length` yang bukan angka
  biasa, bernilai 2^53 atau lebih, atau muncul lebih dari sekali, ditolak
  dengan `400` dan koneksinya ditutup. `dart:io` juga menolak
  sebagian besar di antaranya, biasanya dengan menutup koneksi tanpa jawaban. Body chunked ditolak
  dengan `411` kecuali `HTTP_NATIVE_CHUNKED_BODIES` dinyalakan.
- **Batas header.** Library native itu sendiri menolak head request (baris
  request dan field header) yang lebih dari 16 KiB, atau yang punya lebih dari
  128 field: `431` tanpa body, koneksi ditutup, tanpa baris log, dan tidak
  dihitung. Di bawah itu, `HTTP_MAX_HEADER_BYTES`,
  `HTTP_MAX_HEADER_LINE_BYTES`, dan `HTTP_MAX_HEADERS` berlaku seperti di
  `dart:io`, dengan `431` JSON milik Daravel dan baris log-nya; batas yang
  diatur lebih tinggi tidak berpengaruh melewati batas itu.
- **Load shedding dan batas handler.** `HTTP_MAX_IN_FLIGHT`,
  `HTTP_MAX_QUEUE_DELAY`, dan `HTTP_MAX_CONCURRENCY` berlaku seperti di
  `dart:io`, sejak library native itu menyerahkan sebuah request: request yang
  body-nya (sampai 1 MiB) masih berdatangan belum dihitung in flight, dan
  request yang ditolak sudah dibaca body-nya. Library native itu menyerahkan
  semua yang dibacanya sekaligus, dan Daravel memulainya segenggam demi
  segenggam ([Burst dan badai](#burst-dan-badai)).
- **Request yang tidak bisa dibaca library native** mendapat `400` miliknya
  sendiri, tanpa body JSON Daravel dan tanpa baris log, padahal `dart:io`
  me-route request itu atau menjawabnya dengan `400` milik Daravel:
  - method selain sembilan method standar (`GET`, `HEAD`, `POST`, `PUT`,
    `DELETE`, `PATCH`, `OPTIONS`, `TRACE`, `CONNECT`), dan method yang
    tidak ditulis dengan huruf kapital (`get`, `PURGE`, `QUERY`): `400`
    kosong, dan koneksi ditutup;
  - head yang tidak bisa di-parse (byte NUL di sebuah field, dua field
    `Content-Type`, byte di luar ASCII pada target, `/é` alih-alih
    `/%C3%A9`): `400` kosong, dan koneksi ditutup;
  - lebih dari satu field `Host`, juga jika isinya sama: sama;
  - HTTP/1.1 tanpa field `Host`, juga dengan target absolut: sama. `dart:io`
    melayaninya dengan alamat tempat ia listen, jadi health check yang memakai
    HTTP/1.1 harus mengirim `Host` di sini (di HTTP/1.0 boleh tidak);
  - baris yang diakhiri LF saja: sama;
  - `Host` yang kosong, yang port-nya kosong (`app.example:`), atau yang
    bukan `host[:port]`, target dengan nama pengguna (`http://user@host/`)
    atau `#fragment`, `OPTIONS *`, target dalam bentuk authority (`CONNECT
    host:443`), path atau query yang escape `%`-nya bukan UTF-8
    (`?q=%FF`), dan `Content-Type` yang tidak bisa di-parse pada request
    ber-body: `400 Bad Request` berupa teks biasa. `400` ini membiarkan
    koneksi tetap terbuka, dan request berikutnya di koneksi itu dijawab,
    kecuali jika lebih dari 4 MiB body, atau bagian mana pun dari body
    chunked, masih akan datang: koneksinya lalu ditutup.
- **`Expect`.** `Expect: 100-continue` dijawab `100 Continue` oleh library
  native itu sebelum route berjalan, jadi juga ketika route lalu menolak
  body-nya (sebuah `404`, sebuah `413` untuk panjang yang dideklarasikan
  melebihi `HTTP_MAX_BODY`): klien mulai mengirimnya, dan mendapat jawabannya
  selagi mengirim. `dart:io` tidak mengirimnya, dan klien mengirim body-nya
  setelah menunggu sebentar. `Expect` lainnya mendapat `417` dan koneksinya
  ditutup, padahal `dart:io` me-route request itu.
- **Body request.** Body sampai 1 MiB (`HTTP_NATIVE_INLINE_BODY`, atau
  `HTTP_MAX_BODY` jika lebih kecil) dibaca utuh sebelum request sampai ke
  route; `dart:io` langsung menyerahkan request-nya. Selama body itu datang
  belum ada route yang berjalan, sehingga klien yang pergi di tengah body
  tidak meninggalkan baris log, dan klien yang berhenti mengirim mendapat
  `408` setelah `HTTP_REQUEST_TIMEOUT` berlalu tanpa satu byte pun. Timeout
  itu membatasi setiap penantian, bukan seluruh body: klien yang sesekali
  mengirim satu byte menahan koneksinya dan memori sampai 1 MiB selama ia
  terus begitu. Proxy di depannya yang membatasi hal itu
  (`client_body_timeout` nginx, dan buffering body olehnya). Body yang lebih
  besar, atau yang chunked, dialirkan ke route dalam potongan 64 KiB, atau
  kurang ketika body itu berakhir: route yang membaca body selagi datang tidak
  melihat apa pun dari 64 KiB pertama sebelum potongan itu lengkap.
  `HTTP_MAX_BODY` menolaknya dengan `413` seperti di `dart:io`. Body yang
  dideklarasikan melebihi `HTTP_MAX_BODY` ditolak dengan `413` ketika route
  membacanya, sebelum satu byte pun dibaca, dan koneksinya ditutup. Body yang
  tidak dibaca route tidak menahan jawabannya, seperti di `dart:io`: setelah
  jawaban itu ditulis, kiriman klien yang masih datang dibaca dan dibuang
  paling lama satu detik, lalu koneksinya ditutup. Ada dua batasan di engine
  ini. Selama menulis jawaban, library native itu tidak membaca body lagi:
  klien yang tidak membaca apa pun sebelum selesai mengirim semuanya tidak
  mendapat jawaban yang lebih besar dari buffer socket, dan diputus setelah 30
  detik. Lalu, drain yang berakhir dalam satu detik tadi langsung menutup
  koneksinya, sehingga klien yang masih mengirim bisa mendapat reset alih-alih
  jawabannya.
- **Body chunked yang tidak bisa di-decode** (dengan
  `HTTP_NATIVE_CHUNKED_BODIES` menyala) menggagalkan pembacaan oleh route
  seperti di `dart:io`: sebuah `400` (`Malformed request body.`), dan
  koneksinya ditutup. `400` itu sampai ke klien, padahal `dart:io` menutup
  koneksi tanpa jawaban. Library native itu melaporkan klien yang pergi di
  tengah body chunked dengan cara yang sama, sehingga ia juga tercatat dengan
  `400` itu, padahal `dart:io` mencatat `499`.
- **Respons.** Library native itu menambahkan field `Date`, menulis field
  dengan urutannya sendiri, dan memakai reason phrase-nya sendiri (`418` tidak
  punya, `dart:io` menulis `Status 418`). Request HTTP/1.0 dijawabnya dengan
  `HTTP/1.1`; yang meminta `Connection: keep-alive` tetap mempertahankan
  koneksinya, yang lain dijawab dengan `Connection: close`, sedangkan
  `dart:io` menjawab `HTTP/1.0` dan menutup koneksi. Jawaban streaming untuk
  HTTP/1.0 tidak punya akhir selain akhir koneksinya: yang putus di tengah
  jalan di sini ditutup dengan tertib, dan kliennya mengira bagian itu
  seluruhnya. `dart:io` me-reset koneksinya, kecuali di Windows.
  `Content-Type` dikirim
  apa adanya, seperti di `dart:io`. Nilai field respons yang berisi karakter
  kontrol adalah kesalahan route-nya dan dijawab dengan `500`, seperti di
  `dart:io`; di sini DEL termasuk, sedangkan `dart:io` mengirimnya. Body yang
  lebih panjang atau lebih pendek dari `Content-Length`-nya adalah penulisan
  yang gagal:
  dicatat di log, dihitung, dan koneksinya diputus (jika request-nya punya
  body yang dialirkan dan tidak dibaca route, engine ini justru menjawab
  dengan `500` miliknya, berupa teks biasa). Body respons yang ada di memori
  (teks, JSON) diserahkan utuh ke library native itu, sehingga klien yang
  me-reset koneksi sebelum membacanya tidak dihitung sebagai penulisan yang
  gagal; `dart:io` menghitungnya.
- **Timeout.** Library native itu memberi klien 10 detik untuk mengirim head
  request (`408` jika lewat). `ServeOptions.idleTimeout` menutup koneksi
  keep-alive yang menganggur seperti di `dart:io`.
- **Timer.** Saat sebuah isolate tidak punya request lagi untuk dimulai,
  library native itu bisa menahannya untuk menunggu request berikutnya: sampai
  0,1 ms, atau sampai 1 ms selama penantian yang lebih panjang itu tidak
  memakan lebih dari sekitar seperdelapan waktu. Timer, job dari queue worker
  yang disematkan, atau pesan dari isolate lain bisa terlambat selama itu.
- **Start.** Library native itu mulai listen sesaat sebelum bisa menyerahkan
  koneksi ke sebuah isolate, dan koneksi yang datang di sela itu ditutup tanpa
  jawaban; `dart:io` membuatnya menunggu. Klien yang menghubungi server yang
  sedang start bisa mengalami itu, bukan koneksi yang ditolak. Saat pertukaran
  lewat `SIGHUP`, proxy yang mencantumkan port proses baru bisa menghubunginya
  tepat pada saat itu: untuk `GET` nginx beralih ke proses berikutnya, tetapi
  secara default tidak untuk `POST` yang sudah dikirimnya, yang lalu gagal
  dengan `502`.
- **Drain.** Saat `SIGTERM`, library native itu tetap menerima koneksi selama
  `SHUTDOWN_DRAIN_DELAY` dan `drainGrace` (setiap respons membawa `Connection:
  close`), lalu berhenti menerima dan menutup koneksi yang menganggur; request
  yang datang setelah itu lewat koneksi yang masih terbuka mendapat `503` dari
  library native itu. Koneksi yang diterima menjelang akhir grace dan
  request-nya belum dibaca library native itu ditutup tanpa jawaban: kliennya
  melihat koneksi tertutup sebelum ada respons, yang bagi klien yang mengulang
  request idempoten menjadi alasan untuk mengulang. `dart:io` berhenti
  menerima lebih dulu. `/up/ready` menjawab `503` sejak awal drain di kedua
  engine, jadi arahkan load balancer ke sana seperti di atas. Baris di akhir
  penghentian berisi [`unknown`](#nasib-setiap-koneksi) untuk yang tidak
  disampaikan library itu.
- **Log.** Baris log server di dalam engine ini dibuang: baris itu memuat path
  dan query, yang bisa berisi signature dari signed URL. `print` milik
  aplikasi tetap keluar ke tempat yang sama seperti di `dart:io`. Library
  native-nya menulis sendiri ke standard error, tanpa melewati logger dan
  formatnya: klien yang me-reset koneksinya bisa meninggalkan baris seperti
  `warning(zio): unexpected error: .PIPE (32)`, yang tidak perlu
  ditindaklanjuti.

### Core milik Daravel sendiri
<!-- sha256:09a06e0c499b -->

Core ini adalah library native yang ditulis Daravel sendiri. Ia membaca dan
menulis HTTP/1.1, dan membawa koneksi TCP biasa milik klien MySQL, MariaDB,
PostgreSQL, dan Redis di event loop yang sama; di Linux juga koneksi ke
database lewat [Unix socket](database.md#database-di-mesin-yang-sama)-nya.
Koneksi dengan TLS tetap di `dart:io`. WebSocket berjalan di atasnya.

Core ini eksperimental, sama seperti engine-nya: pemakaiannya masih sedikit, dan
jawabannya bisa berubah di rilis minor. `HTTP_NATIVE_BACKEND=relic` lalu restart
mengembalikan `relic_native`, `DARAVEL_ENGINE=io` mengembalikan `dart:io`,
keduanya tanpa build baru.

`dart build cli` dan `dart run` mengambil library rilis untuk platform tersebut
satu kali, dari rilis Daravel di GitHub, lewat proxy yang disebut `HTTPS_PROXY`
kalau ada, lalu menyimpannya untuk build berikutnya. File dengan SHA-256 yang
berbeda dari yang tercatat di package menghentikan build. Pengambilan yang gagal
hanya memberi peringatan: build berlanjut tanpa library itu, server berjalan di
`relic_native`, dan build berikutnya mencoba lagi. Kalau setiap pengambilan
menunggu jaringan yang tidak menjawab (5 detik untuk koneksinya), `core: false`
menghentikannya. Library itu tersedia untuk Linux dengan glibc 2.28 atau yang
lebih baru dan untuk macOS, di x64 dan arm64; di tempat lain, misalnya di
Windows, `relic_native` yang melayani.

`pubspec.yaml` milik aplikasi (dalam pub workspace, `pubspec.yaml` root-nya:
`dart` tidak membaca setelan ini di tempat lain) bisa menentukan lain:

```yaml
# pubspec.yaml
hooks:
  user_defines:
    daravel_native:
      core: true
```

| | |
|---|---|
| tidak diisi | Mengambil library itu; build yang tidak bisa mengambilnya berlanjut tanpanya. |
| `core: true` | Sama, tetapi pengambilan yang gagal menghentikan build: untuk CI yang tidak boleh merilis server tanpa core ini. |
| `core: false` | Tidak mengambil apa pun. Build-nya tidak punya library core. |
| `core_lib: path/to/libdaravel_native.so` | Memakai library yang Anda build sendiri dari `packages/daravel_native/native`, tanpa pemeriksaan apa pun. |

Server tanpa library itu berjalan di `relic_native`, dan menyebut alasannya saat
start. Dengan `HTTP_NATIVE_BACKEND=core` server memberi satu peringatan lalu
melayani dengan `dart:io`. `dartisan doctor` menyebutkannya lebih dulu.

Core ini lebih dekat ke `dart:io` daripada `relic`:
body request, method yang tidak umum, dan batas `HTTP_MAX_*`
berlaku seperti di sana, dan seperti `dart:io` ia menolak trailer setelah body
chunked serta baris kosong sebelum sebuah request.
`HTTP_NATIVE_CHUNKED_BODIES` tidak berlaku baginya: body chunked diterima
seperti di `dart:io`. Worker isolate yang hilang diganti seperti di sana:
koneksinya ditutup, dan yang lain terus melayani di port yang sama.
`HTTP_NATIVE_MAX_CONNECTIONS` juga menghitung WebSocket, dan tiap isolate
menghitung sendiri. Yang sengaja berbeda:

- **Lebih banyak request ditolak.** `400` dan koneksinya ditutup, sedangkan
  `dart:io` melayaninya: tidak ada field `Host` di HTTP/1.1; field yang
  dilanjutkan di baris berikutnya; baris di head yang hanya diakhiri LF;
  target berupa URL utuh
  (`GET http://a/ HTTP/1.1`) yang host atau port-nya bukan yang di `Host`,
  yang memuat nama user, atau yang skemanya bukan `http` dan `https`; byte di
  luar ASCII di target (`/é` alih-alih `/%C3%A9`); daftar di
  `Transfer-Encoding` dengan elemen kosong; chunk di HTTP/1.0. Dua pembaca bisa
  berbeda pendapat tentang isi request seperti itu, dan begitulah sebuah
  request diselundupkan melewati proxy. Health check yang memakai HTTP/1.1 harus mengirim `Host`.
- **Yang ditolaknya sendiri tidak sampai ke aplikasi**: `400` tadi, `408`
  untuk head yang tidak tiba dalam `HTTP_REQUEST_TIMEOUT`, dan `431` untuk
  head yang jauh melewati batas tidak punya baris log dan tidak dihitung.
- **`Expect: 100-continue` dijawab** dengan `100 Continue` ketika route mulai
  membaca body-nya, jadi request yang ditolak sebelum itu (sebuah `404`, sebuah
  `413` untuk panjang yang dideklarasikan) hanya mendapat jawabannya. `dart:io`
  tidak mengirimnya, dan klien mengirim body-nya setelah menunggu sebentar.
- **Jawaban tidak menunggu body** yang tidak dibaca route-nya. `dart:io` memberi
  body sampai 256 KiB waktu paling lama satu detik untuk tiba, baru menjawab.
- **Klien yang tidak mengirim apa pun dari body request** selama
  `HTTP_REQUEST_TIMEOUT` mendapat `408`, juga ketika timeout route-nya lebih
  panjang atau tidak ada. Setelah itu, atau setelah chunk yang tidak masuk
  akal, handler punya waktu selama itu sekali lagi untuk menjawab sebelum
  koneksinya ditutup.
- **Klien yang tidak mengambil apa pun dari jawabannya** selama
  `HTTP_NATIVE_SEND_TIMEOUT`, atau tanpa itu selama `HTTP_SEND_TIMEOUT` (300
  detik), diputus. Sistem klien bisa mengonfirmasi beberapa megabyte
  sekaligus, jadi dengan 300 detik klien yang mengambil [kurang dari sekitar
  7 KB per detik](configuration.md) juga bisa diputus. `dart:io` berlaku sama
  setelah `HTTP_SEND_TIMEOUT` di Linux, menurut byte yang sudah sampai, dan
  tetap menunggu klien seperti itu di sistem lain, yang tidak memberi tahu
  berapa.
  Koneksi client `Response.sse` yang [diputus karena lambat](responses.md)
  ditutupnya setelah 30 detik.
- **Setelah `413` koneksinya selalu ditutup.**
- **`Connection: upgrade` tidak mengubah apa pun pada body.** Request yang
  meminta upgrade yang tidak dilakukan route-nya dibaca seperti request lain,
  dan koneksinya berlanjut. `dart:io` berlaku sama untuk protokol apa pun
  selain `websocket`, dan route-nya tidak melihat kata `upgrade` di
  `Connection`; untuk `websocket`, `dart:io` tidak memberi route-nya body,
  menjawab, lalu menutup koneksi.
- **Koneksinya berlanjut** setelah request HTTP/1.0 dengan `Connection:
  keep-alive`, dan setelah body chunked yang tiba bersama head-nya dan tidak
  dibaca route-nya. `dart:io` menutupnya.
- **Batas untuk head** (`HTTP_MAX_HEADER_BYTES`) menghitung target berupa URL
  utuh tanpa skema dan host-nya. `dart:io` menghitung head tanpa `upgrade`
  yang diabaikannya (paling banyak 256 byte).
- **Respons yang ada di memori dianggap terkirim** begitu core menerimanya,
  jadi klien yang pergi sebelum membacanya bukan penulisan yang gagal.
- **Koneksi baru segera diterima.** Di setiap putaran event loop core menerima
  sampai 256 koneksi baru, `dart:io` beberapa saja. Jadi saat badai mereka
  menunggu di server, bukan di antrean kernel, dan menolaknya lebih ringan.
- **Dua server milik satu user bisa mendengarkan di satu port** (Linux), lalu
  berbagi request-nya: itu untuk serah terima ke proses baru. Server yang tidak
  sengaja dijalankan di samping yang lain tidak gagal dengan `Address already
  in use`; ia mencatat `warning` dengan port itu.
- **Jika core itu sendiri gagal**, isolate-nya kehilangan koneksi yang ada,
  mencatatnya di log, dan terus melayani; pada kali keempat dalam satu menit
  prosesnya berakhir dengan exit code 70. Jalankan di bawah sesuatu yang
  menyalakannya lagi (di atas).

### Isi package ini
<!-- sha256:9ba64bb27fcc -->

Library `relic` berasal dari
[`relic_native`](https://pub.dev/packages/relic_native), bagian dari Relic milik
Serverpod, yang versinya dicetak `dartisan doctor`; library `core` buatan
Daravel sendiri, ditulis dengan Rust. Nama package, `withNativeEngine()`, dan setelannya mengikuti perannya, jadi
semuanya tetap sama seandainya library lain menggantikannya; perbedaan dengan
`dart:io` (di atas) bisa berubah saat itu, dan changelog menyebutkannya.

`daravel_native` berlisensi MIT, seperti bagian Daravel lainnya; relic_native
berlisensi BSD-3-Clause. `daravel_native` adalah package Daravel yang
independen, tidak berafiliasi dengan, tidak disponsori, dan tidak didukung
oleh Serverpod AB maupun penulis Relic. `dart build cli` menambahkan library
prebuilt milik relic_native ke bundle, dan library itu secara statis memuat
AWS-LC (Apache-2.0/ISC, dengan bagian MIT dan MIT-0), zlib (lisensi Zlib), zio
dan ztls (MIT), runtime Zig (MIT, dengan kode dari musl), serta, di Windows,
sebagian mingw-w64; di Linux library itu juga memuat beberapa objek
`libc_nonshared` dari glibc (LGPL-2.1-or-later, dengan pengecualian glibc yang
mengizinkannya di-link ke program apa pun). Aplikasi yang didistribusikan ke
pihak lain (image Docker, installer, server pelanggan) menyertakan
[THIRD_PARTY_NOTICES.md](https://github.com/daravel-dev/daravel/blob/main/packages/daravel_native/THIRD_PARTY_NOTICES.md)
milik package ini. Apache-2.0 tidak cocok dengan GPL-2.0-only: aplikasi dengan
lisensi itu sebaiknya tidak mendistribusikan library-nya.

## Topologi
<!-- sha256:b5fb16bac27b -->

Jalankan Daravel di belakang reverse proxy (Caddy, nginx) yang mengakhiri TLS
dan mengompresi respons, lalu percayai proxy itu secara eksplisit, untuk
header yang diisinya (nginx dengan baris `proxy_set_header` yang biasa:
`for,proto`; lihat [Di belakang load balancer](#di-belakang-load-balancer)
untuk yang lain):

```bash
TRUSTED_PROXIES=10.0.0.0/8
TRUSTED_HEADERS=for,proto
```

Tanpa itu, header `X-Forwarded-*` diabaikan.

Proxy itu juga menjauhkan klien yang lambat dari aplikasi. Tanpa proxy, pada
`dart:io`, klien yang tidak pernah menyelesaikan bagian awal request-nya
(baris request dan header) menahan koneksinya selama 1 sampai 2 kali
`HTTP_IDLE_TIMEOUT` (default 60 detik): turunkan nilainya bila tidak ada apa
pun di depan aplikasi. Klien yang membaca jawaban besar dengan lambat menahan
seluruh jawaban itu di memori
([Jawaban besar dan klien yang lambat](responses.md#jawaban-besar-dan-klien-yang-lambat)).

Aturan di proxy yang menjaga sebuah path harus membandingkan path itu setelah
di-decode, sebab `/%61dmin` adalah `/admin`. nginx melakukannya untuk `location`;
di HAProxy bandingkan `path,url_dec`, bukan `path`. Jaga juga rutenya di
aplikasi: middleware pada rute itu berlaku bagaimanapun path-nya ditulis.

Pada [engine native](#engine-http-native-eksperimental) proxy itu bukan
pilihan: proxy itu harus membingkai ulang body request (buffering request
bawaan nginx, Caddy, HAProxy), dan tidak ada klien yang menjangkau engine
ini secara langsung.

### Di belakang load balancer
<!-- sha256:f8a4f541ef60 -->

Load balancer atau proxy terhubung ke aplikasi atas namanya sendiri, jadi
alamat, skema, dan host request adalah miliknya, kecuali aplikasi
memercayai header yang ditambahkannya. `TRUSTED_PROXIES` menyebut peer yang
dipercaya: daftar alamat dan rentang CIDR yang dipisah koma
(`10.0.0.0/16,192.168.1.10`), atau `*` untuk semua peer. Lalu Daravel
memasang `TrustProxiesMiddleware` paling awal, setelah metrics dan sebelum
mode maintenance serta middleware Anda sendiri, seperti middleware
`trustProxies` di Laravel. Bila tidak diisi atau kosong, tidak ada peer
yang dipercaya. Nilai yang bukan alamat atau rentang menghentikan boot
dengan `ConfigException`.

`TRUSTED_HEADERS` membatasi header yang diambil dari peer tepercaya:
`for`, `proto`, `host`, dan `port` (`X-Forwarded-For`, `-Proto`, `-Host`,
`-Port`), atau `aws-elb` untuk `for,proto,port`. Bila tidak diisi, keempatnya
diambil. Di kode, `withMiddleware` melakukan hal yang sama, seperti
`$middleware->trustProxies(at:, headers:)` di Laravel; yang diaturnya
mengalahkan environment (`at: []` tidak memercayai siapa pun), dan
`TrustProxiesMiddleware` yang Anda pasang sendiri di stack global dipakai
sebagai gantinya, termasuk yang dipasang service provider saat boot.
Request id dari peer tepercaya
(`REQUEST_ID_TRUST_HEADER`) diambil apa pun isi `TRUSTED_HEADERS`:

```dart
.withMiddleware((middleware) {
  middleware.trustProxies(
    at: ['10.0.0.0/16'],
    headers: TrustProxiesMiddleware.awsElbHeaders,
  );
})
```

Percayai hanya header yang diisi atau ditimpa proxy Anda di setiap
request. Header yang diteruskannya tanpa diubah adalah milik klien,
sehingga klien bisa memilih `request.host`, `request.port`, dan `fullUrl`:

- **AWS ALB** menambahkan ke `X-Forwarded-For` serta mengisi
  `X-Forwarded-Proto` dan `-Port`, dan mempertahankan `Host` dari klien;
  `X-Forwarded-Host` dari klien diteruskannya. Percayai subnet VPC tempat
  load balancer berjalan (`TRUSTED_PROXIES=10.0.0.0/16`) dengan
  `TRUSTED_HEADERS=aws-elb` (`for,proto,port`). Pertahankan mode
  pemrosesan X-Forwarded-For-nya `append`
  (`routing.http.xff_header_processing.mode`, default): `preserve`
  meneruskan header milik klien tanpa diubah, sehingga klien yang memilih
  `request.ip`, dan `remove` menyisakan alamat ALB sendiri. Client port
  preservation (`routing.http.xff_client_port.enabled`) boleh menyala:
  hop-nya lalu berbentuk `alamat:port`, dan portnya dibuang (lihat di
  bawah).
- **CloudFront di depan ALB** sampai ke aplikasi lewat ALB, yang
  menambahkan alamat CloudFront ke `X-Forwarded-For` serta mengisi
  `-Proto` dan `-Port` untuk koneksi dari CloudFront: pakai juga
  `TRUSTED_HEADERS=aws-elb` di sini. Skemanya adalah skema dari CloudFront
  ke ALB: dengan origin protocol policy HTTPS saja selalu `https`, jadi
  buat juga viewer protocol policy mengalihkan HTTP ke HTTPS (atau HTTPS
  saja); "Match viewer" memberi skema penonton. Percayai subnet ALB
  seperti di atas.
  Percayai juga rentang CloudFront yang dipublikasikan hanya bila
  `request.ip` harus alamat penonton, bukan alamat CloudFront. Teruskan
  header `Host` ke origin, atau `request.host` menjadi nama ALB.
- **nginx** hanya mengisi header yang diperintahkan dan meneruskan yang
  lain, jadi dengan baris yang biasa
  `proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;` dan
  `proxy_set_header X-Forwarded-Proto $scheme;` pakai
  `TRUSTED_HEADERS=for,proto` (dengan `proxy_set_header Host $host;` untuk
  host). Untuk memercayai keempatnya, timpa juga dua yang lain:
  `proxy_set_header X-Forwarded-Host $host;` dan
  `proxy_set_header X-Forwarded-Port $server_port;`.
- **Caddy** (`reverse_proxy`) mengisi `X-Forwarded-For`, `-Proto`, dan
  `-Host`, mengabaikan milik klien, dan meneruskan `X-Forwarded-Port`:
  pakai `TRUSTED_HEADERS=for,proto,host`.
- **Satu nginx atau Caddy di mesin yang sama**: `TRUSTED_PROXIES=127.0.0.1`,
  dengan header di atas.
- `*` memercayai peer mana pun yang terhubung, seperti Laravel: hanya
  peer itu yang dihitung sebagai proxy di `X-Forwarded-For`, jadi klien
  adalah alamat paling kanan di sana, alamat yang dilihat peer itu.
  Pakai hanya bila tidak ada yang bisa menjangkau aplikasi selain proxy,
  karena peer mana pun bisa mengisi skema dan host.
- Setiap hop `X-Forwarded-For` dibaca seperti Laravel membacanya:
  `203.0.113.7:50001` adalah `203.0.113.7` (gateway seperti Azure
  Application Gateway menambahkan port klien, yang tanpa ini memberi
  setiap koneksi `request.ip` dan batas laju sendiri),
  `[2001:db8::7]:443` adalah `2001:db8::7`, dan hop yang bukan alamat
  dibuang. Hop seperti itu (`unknown`, `_hidden`) menyembunyikan hop di
  kirinya: klien adalah alamat tak tepercaya paling kanan di sebelah
  kanannya (`unknown, 198.51.100.7` menghasilkan `198.51.100.7`), dan
  hanya bila tidak ada, hop tepercaya pertama sesudahnya, atau peer.
  `request.ips` berisi hop yang terbaca, tanpa portnya.
- Peer IPv4 di socket dual-stack (`::ffff:10.0.0.1`) cocok dengan rentang
  IPv4, dan rentang yang ditulis `::ffff:10.0.0.0/104` (IPv4-mapped, /96
  atau lebih panjang) adalah rentang IPv4. Rentang IPv6 lain (`::/0`,
  `::ffff:0:0/95`) tidak memuat alamat IPv4, mapped atau tidak.
  Laravel juga mencocokkan alamat mapped dengan rentang IPv6 dan tidak
  pernah mencocokkan peer IPv4 dengan rentang mapped; Daravel membaca
  alamat mapped sebagai host IPv4-nya, agar `::/0` tidak memercayai setiap
  klien IPv4 di socket dual-stack.

Dengan proxy dipercaya, `request.url` dan `request.fullUrl` adalah URL yang
diminta klien: skema, host, dan port dari proxy, dan `fullUrl` dengan
query string dalam urutan yang dikirim (Laravel mengurutkannya menurut key;
Daravel mempertahankan urutannya). Escape karakter yang tidak memerlukannya
di-decode, seperti `Uri` Dart membaca request (`%7e` menjadi `~`).
`request.fullUrlWithQuery({'page': 2})` dan `fullUrlWithoutQuery('page')`
mengubah query, di-encode seperti
`http_build_query` di PHP.

Biarkan proxy itu menyangga respons (nginx `proxy_buffering on`, nilai
bawaannya): proxy membaca respons besar sekaligus, sehingga klien yang
berhenti membaca menahan buffer proxy, bukan salah satu slot in-flight
aplikasi. Tanpa proxy seperti itu, klien yang berhenti membaca menahan
respons dan slotnya sampai [`HTTP_SEND_TIMEOUT`](configuration.md)
memutusnya (300 detik; dengan `dart:io` hanya di Linux).
[Server-sent events dan WebSocket](responses.md#server-sent-events-dan-websocket)
juga punya batasnya sendiri.

## Secret: file environment terenkripsi
<!-- sha256:9e52beda094f -->

`dartisan env:encrypt` menulis `.env.encrypted` (atau
`.env.production.encrypted` dengan `--env=production`) dalam format
`php artisan env:encrypt`, sehingga kedua framework bisa membaca file yang
ditulis framework lainnya. File terenkripsi boleh di-commit; kuncinya tetap
di secret manager Anda:

```bash
dart run bin/dartisan.dart env:encrypt --env=production   # mencetak kunci baru
dart run bin/dartisan.dart env:encrypt --readable         # nama variabel tetap terlihat di diff
dart run bin/dartisan.dart env:decrypt --key=base64:...   # kembali ke .env
```

Saat runtime, set `DARAVEL_ENV_ENCRYPTION_KEY` (atau
`LARAVEL_ENV_ENCRYPTION_KEY`) dan aplikasi mendekripsi `.env.encrypted` dan
`.env.{APP_ENV}.encrypted` di memori saat boot; tidak ada `.env` biasa yang
ditulis ke disk. `.dockerignore` yang dihasilkan meloloskan file terenkripsi
ke dalam image. Kunci yang salah atau file yang
rusak, juga yang kosong, menghentikan boot dengan error yang jelas,
dan `dartisan doctor` memperingatkan bila sebuah file terenkripsi tidak
punya kunci.

`dartisan env:obfuscate --only=API_TOKEN` menulis kelas Dart yang nilainya
di-mask dengan XOR, sehingga tidak muncul saat `strings` membaca aplikasi
yang sudah dikompilasi (berguna untuk kunci yang dikompilasi ke dalam
client). Di host Linux, aplikasi itu adalah `lib/libdartaotserver.so`, bukan
launcher `bin/server`: periksa dengan `strings -a lib/libdartaotserver.so`,
atau cari di seluruh bundle. Ini obfuskasi, bukan enkripsi: mask-nya ikut di
aplikasi terkompilasi yang sama, jadi tidak menggantikan `env:encrypt` untuk
secret sungguhan.

## Satu proses: queue dan scheduler tertanam
<!-- sha256:e229920f021e -->

Deployment kecil (satu VPS, satu container) bisa menjalankan HTTP, sebuah
queue worker, dan scheduler dalam satu proses:

```bash
dart run bin/dartisan.dart serve --embed-queue --embed-scheduler
SERVER_EMBED_QUEUE=true SERVER_EMBED_SCHEDULER=true bin/server   # sama, dari bundle
```

Queue worker (di `SERVER_EMBED_QUEUES`, default-nya queue default) dan
scheduler masing-masing berjalan di isolate sendiri, sehingga job tidak
pernah memblokir event loop HTTP. Keduanya memakai coordinator server yang
sama, sehingga penyimpanan cache `process`, rate limit, dan lock-nya sama
dengan yang dilihat worker HTTP: token yang dicabut sebuah job ditolak pada
request berikutnya. Isolate yang berakhir dengan
sendirinya (worker yang restart setelah `queue:restart` atau setelah sebuah
job timeout) langsung dijalankan lagi; isolate yang crash dijalankan lagi
setelah satu detik per crash dalam satu menit terakhir, dan sekali semenit,
masing-masing dicatat sebagai error, setelah lebih dari lima crash dalam
semenit, sehingga tidak pernah ditinggalkan selama server berjalan. Error
asinkron yang tidak tertangkap di salah satu isolate (future fire-and-forget
di listener atau task background) dicatat ke log alih-alih mengakhirinya.
Saat `SIGTERM`, job atau tick yang sedang berjalan diberi waktu
`SHUTDOWN_TIMEOUT` untuk selesai. Console command yang terjadwal berjalan bila
server dijalankan dengan `dartisan serve`; bila dijalankan sebagai
`bin/server`, scheduler tertanam menjalankan job, closure, dan task `exec`.
Mode tertanam butuh database yang tidak di memori (`:memory:` ditolak) dan
queue selain
`memory`, yang job-nya tetap berada di isolate yang men-dispatch-nya (`serve`
menolaknya, seperti dengan `APP_ISOLATES` di atas 1). Untuk beberapa instance,
pertahankan satu scheduler tertanam (atau jalankan `schedule:work`
terpisah) dan skalakan queue worker secara terpisah.

Secara default queue worker tertanam adalah satu worker: ia menjalankan satu job pada satu
waktu, dari queue yang disebut `SERVER_EMBED_QUEUES`
(`high,default,emails`), queue pertama lebih dulu, atau hanya dari
`QUEUE_DEFAULT` bila variabel itu tidak disetel. Pada queue yang menyimpan
job (`database`, `redis`), job yang dikirim ke queue di luar daftar itu
(`.onQueue('reports')`) menunggu sampai ada worker yang mengambil job dari
queue itu: sebut setiap queue yang dipakai aplikasi. Dengan queue database,
`dartisan doctor` mencatat setiap queue yang job-nya sudah menunggu lebih
dari lima menit dan menyebut kemungkinan penyebabnya
(`SERVER_EMBED_QUEUES=default,reports` yang perlu disetel, queue yang
di-pause, job milik runtime lain, atau worker yang tertinggal); dengan
`redis` tidak ada catatan. Catatan tidak pernah menggagalkan `doctor
--production`: deploy atau restart yang dijaganya justru yang menghabiskan
antrean itu.

Satu worker berarti satu job yang lama (sebuah video, ekspor besar)
menahan setiap queue di belakangnya. `SERVER_EMBED_QUEUE_WORKERS`
menjalankan beberapa worker sebagai gantinya, seperti program Supervisor
berisi `queue:work --queue=...`: grup dipisahkan `;`, masing-masing berisi
queue milik worker-nya menurut urutan pengerjaan, dan `*N` untuk N worker
pada queue itu.

```bash
SERVER_EMBED_QUEUE=true
SERVER_EMBED_QUEUE_WORKERS="webhooks,messages;media*2"
```

Ini menjalankan tiga isolate queue, `queue:1` pada `webhooks` lalu
`messages`, serta `queue:2` dan `queue:3` pada `media`: job `media` yang
lama tidak lagi menunda webhook, dan dua job `media` berjalan sekaligus
(driver queue memberikan setiap job kepada satu worker). Variabel ini
menggantikan `SERVER_EMBED_QUEUES`, yang diabaikan selama ada grup yang
disebut, dan hanya berjalan dengan `SERVER_EMBED_QUEUE=true` (jika tidak,
server mencatat peringatan). Setiap worker adalah isolate tersendiri,
dijalankan ulang sendiri seperti satu worker tadi, dan semuanya berhenti
dalam `SHUTDOWN_TIMEOUT` yang sama saat server melakukan drain.
Worker-worker itu ikut dihitung dalam anggaran isolate yang dipakai server
untuk menentukan ukurannya: masing-masing mengambil bagian core yang
disisakan `APP_ISOLATES=auto` dan konkurensi hashing default untuk HTTP.
Masing-masing juga membuka pool database sendiri: N worker memakai N ×
`DB_POOL_SIZE` dari `max_connections` database, dan `dartisan doctor`
menghitungnya di baris pool koneksinya.
Grup tanpa queue, atau jumlah di luar 1 sampai 64, membuat `serve` tidak
mau berjalan dengan menyebut variabelnya. `dartisan doctor` juga membaca
grup-grup itu, dan menyarankan satu grup tambahan untuk queue yang job-nya
tidak diambil siapa pun.

Untuk jumlah worker yang mengikuti antrean, atau penyeimbangan per queue,
tanamkan Horizon (`serve --embed-worker=horizon`) dengan plan supervisor
yang menyebut queue-queue itu dan mengizinkan lebih dari satu worker secara
keseluruhan (`maxProcesses` menentukan jumlah maksimum worker per plan dan
default-nya 1, lihat [Horizon](horizon.md)), atau jalankan proses worker
sendiri (`queue:work --queue=reports`).

## Google Cloud Run
<!-- sha256:0bc89eaee3e1 -->

`Dockerfile` yang dihasilkan berjalan di Cloud Run tanpa perubahan: ia
mendengarkan `PORT` yang disuntikkan, menulis log JSON ke stdout (diurai oleh
Cloud Logging), dan menyertakan `bin/dartisan` di samping `bin/server` untuk
command sekali jalan.

```bash
REGION=asia-southeast2
IMAGE=$REGION-docker.pkg.dev/$PROJECT/daravel/api:$(git rev-parse --short HEAD)
SQL=$PROJECT:$REGION:main          # instance Cloud SQL untuk PostgreSQL

gcloud artifacts repositories create daravel --repository-format=docker --location=$REGION
gcloud builds submit --tag $IMAGE

# Secret, sekali saja: APP_KEY dari `dartisan key:generate --show` dan password DB
printf '%s' 'base64:...' | gcloud secrets create app-key --data-file=-
printf '%s' '...'        | gcloud secrets create db-password --data-file=-

gcloud run deploy api --image $IMAGE --region $REGION \
  --add-cloudsql-instances $SQL \
  --set-env-vars "DB_CONNECTION=pgsql,DB_HOST=/cloudsql/$SQL,DB_DATABASE=app,DB_USERNAME=app,APP_ISOLATES=2,DB_POOL_SIZE=5,SHUTDOWN_TIMEOUT=8s,QUEUE_CONNECTION=database" \
  --set-secrets "APP_KEY=app-key:latest,DB_PASSWORD=db-password:latest" \
  --cpu 2 --memory 512Mi --concurrency 200
```

- **Cloud SQL.** `--add-cloudsql-instances` me-mount Unix socket instance di
  bawah `/cloudsql/`; `DB_HOST` yang di-set ke direktori itu terhubung
  melaluinya (seperti di Laravel). Pertahankan `DB_SSLMODE=disable` untuk
  socket; bila memakai IP privat, set `DB_HOST` ke IP tersebut dan
  `DB_SSLMODE=require`.
- **Koneksi.** Setiap isolate punya pool sendiri, sehingga database melihat
  hingga `instance × APP_ISOLATES × DB_POOL_SIZE` koneksi. Batasi
  `--max-instances` agar sesuai `max_connections` instance database.
- **Isolate.** Samakan `APP_ISOLATES` dengan `--cpu`.
- **Instance.** Cloud Run menjalankan beberapa instance dari service:
  tambahkan `APP_CLUSTERED=true` dan simpan cache, rate limit, dan lock di
  database ([Beberapa replika](#beberapa-replika)).
- **Shutdown.** Cloud Run mengirim `SIGTERM` lalu mematikan container 10
  detik kemudian; `SHUTDOWN_TIMEOUT=8s` menuntaskan request yang sedang
  berjalan di dalam rentang itu.
- **Probe.** Arahkan startup probe ke `/up/ready` (mengecek database) dan
  liveness probe ke `/up`, di YAML service atau di console.

Migrasi dijalankan sebagai Cloud Run job dari image yang sama, sebelum
trafik pindah ke revisi baru:

```bash
gcloud run jobs deploy migrate --image $IMAGE --region $REGION \
  --set-cloudsql-instances $SQL \
  --set-env-vars "DB_CONNECTION=pgsql,DB_HOST=/cloudsql/$SQL,DB_DATABASE=app,DB_USERNAME=app" \
  --set-secrets "APP_KEY=app-key:latest,DB_PASSWORD=db-password:latest" \
  --command /app/bin/dartisan --args migrate
gcloud run jobs execute migrate --region $REGION --wait
```

Service Cloud Run hanya berjalan selama menangani request, jadi pekerjaan
latar belakang dipindahkan ke job yang dijalankan Cloud Scheduler, di-build
dengan cara yang sama: scheduler sebagai `--args schedule:run` setiap menit,
dan queue worker sebagai `--args queue:work,--stop-when-empty,--max-time=540`
setiap beberapa menit. Untuk queue yang terus sibuk, jalankan `queue:work`
di VM (bagian berikut).

## VPS dengan systemd dan Caddy
<!-- sha256:18c08ef29c1f -->

Build bundle di mesin dengan OS dan arsitektur CPU yang sama dengan server
(atau di CI), dengan `bin/dartisan` disertakan:

```bash
dart run bin/dartisan.dart build --with-cli
RELEASE=/srv/api/releases/$(date +%Y%m%d%H%M%S)
rsync -a build/server/bundle/ deploy@vps:$RELEASE/
ssh deploy@vps "cd $RELEASE && ln -s /srv/api/shared/.env .env \
  && ln -s /srv/api/shared/storage storage \
  && ./bin/dartisan migrate && ./bin/dartisan doctor --production \
  && ln -sfn $RELEASE /srv/api/current \
  && sudo systemctl restart api api-queue api-schedule"
```

Aplikasi membaca `.env` dari direktori kerjanya, jadi setiap rilis menautkan
`.env` dan `storage/` bersama. Rollback berarti mengarahkan `current` ke
rilis sebelumnya lalu me-restart.

Restart ini meninggalkan jeda satu detik atau lebih, selama rilis baru boot, dan
selama itu proxy menjawab `502`. [Deploy tanpa jeda](#deploy-tanpa-jeda)
menggantikannya, juga untuk server satu proses
([di belakang nginx](#satu-server-di-belakang-nginx)).

Kalau database-nya juga berjalan di server ini, hubungi lewat
[Unix socket](database.md#database-di-mesin-yang-sama)-nya: beban CPU-nya lebih
ringan daripada TCP. Dengan `PrivateTmp=true`, seperti di unit di bawah, socket
yang ada di `/tmp` tidak terlihat oleh aplikasi.

`doctor` memeriksa direktori tempat command itu dijalankan; karena itu
perintah di atas pindah dulu ke direktori rilis. Di sana `doctor` melaporkan
`Build bundle at ...` dan memeriksa `.env` rilis itu, apakah `storage/` bisa
ditulis, database, dan port. Hanya pengecekan source tree
(`package_config.json` dengan `--fix-tooling`, hook sqlite3 di pubspec) yang
tidak berlaku untuk bundle, dan satu baris menyebutnya sebagai dilewati.
Bila dijalankan lewat path-nya dari direktori lain, `doctor` tetap menemukan
bundle di samping executable-nya, tetapi memberi peringatan: aplikasi
membaca `.env`, `storage/`, dan `public/` dari working directory, jadi
`bin/server` dan `bin/dartisan` harus dijalankan di direktori bundle (unit
di bawah mengatur `WorkingDirectory`). Dengan `--production`, peringatan itu
menggagalkan gate. Job yang menunggu di queue (`api-queue` berhenti, atau
tertinggal) hanya catatan di sana: restart sesudahnya tetap berjalan. Port
yang sudah dipakai juga hanya menjadi catatan: saat redeploy, server yang
akan diganti masih memegangnya sampai restart yang diizinkan gate, jadi
`doctor --production` tetap lolos. `doctor` tidak bisa membedakan server
itu dari program lain di port tersebut. Selama ada yang lain listen di sana,
`serve` yang baru gagal saat bind (`Address already in use`), tetapi baru
setelah perintah di atas memindahkan `current` (arahkan kembali ke rilis
sebelumnya untuk rollback). Itu juga berlaku untuk server Daravel yang lain:
isolate dalam satu proses bisa berbagi port, dua proses tidak, jadi server baru
tidak bisa start di samping yang lama di port yang sama, kecuali dengan
`HTTP_NATIVE_BACKEND=core` di Linux ([Deploy tanpa jeda](#deploy-tanpa-jeda)
menunjukkan kedua cara yang berhasil). Error bind lain, misalnya `APP_HOST` yang bukan alamat mesin
ini atau port yang tidak boleh di-bind, tetap peringatan dan menggagalkan
gate.

`/etc/systemd/system/api.service`:

```ini
[Unit]
Description=Daravel API
After=network-online.target postgresql.service
Wants=network-online.target

[Service]
User=daravel
WorkingDirectory=/srv/api/current
ExecStart=/srv/api/current/bin/server
Environment=APP_ISOLATES=4 SHUTDOWN_TIMEOUT=25s
LimitNOFILE=65536:524288
Restart=always
RestartSec=2
KillSignal=SIGTERM
TimeoutStopSec=30
NoNewPrivileges=true
ProtectSystem=strict
ReadWritePaths=/srv/api/shared/storage
PrivateTmp=true

[Install]
WantedBy=multi-user.target
```

`LimitNOFILE` menaikkan jumlah file yang boleh dibuka server (batas
lunaknya, dengan batas keras systemd tetap). Setiap koneksi adalah satu
file, begitu juga setiap koneksi database dan setiap file yang terbuka;
bawaan systemd untuk sebuah service adalah 1024
(`DefaultLimitNOFILE=1024:524288`), dan VM Dart tidak menaikkannya. Lewat
dari itu server berhenti menerima koneksi: koneksi baru menunggu di antrean
kernel tanpa jawaban sampai ada file yang ditutup, sehingga klien dan proxy
kehabisan waktu, dan tidak ada yang dicatat di log untuk koneksi itu;
apa pun lainnya yang membuka file atau koneksi gagal dengan
`Too many open files`. Unit queue dan scheduler di bawah memegang sedikit
file dan memakai bawaannya; queue atau scheduler yang di-embed berjalan di
proses server dan berbagi batasnya.

Server, `queue:work`, `schedule:work`, dan `horizon` meminta glibc mengembalikan
memori bekas upload atau download yang besar begitu dilepas (sejak 1.36.0). Bila
dibiarkan, glibc menyimpan buffer seperti itu, per thread, sehingga proses tetap
kira-kira sebesar saat melayani file itu, di engine mana pun. Ini bukan
kebocoran, tetapi batas memori (`MemoryMax`, atau batas container) jadi lebih
dekat. Setelah enam client masing-masing mengirim dan mengambil delapan file 30
MB, server dengan dua isolate memegang 400 sampai 450 MB, dan 90 sampai 190 MB
dengan ini, dengan waktu prosesor yang sama (masing-masing tiga kali uji).
Upload 300 KB memakai sekitar sepersepuluh lebih banyak waktu prosesor, jawaban
seukuran itu sama saja.
`MEMORY_GIVE_BACK=false` membiarkan glibc seperti bawaannya. Begitu juga setiap
`MALLOC_ARENA_MAX`, `MALLOC_MMAP_THRESHOLD_`, `MALLOC_TRIM_THRESHOLD_`, dan
`GLIBC_TUNABLES` untuk apa yang diaturnya: glibc membacanya saat proses dimulai,
jadi tempatnya di unit, atau di `environment:` sebuah container, bukan di
`.env`. Di 1.35.0 dan sebelumnya, `MALLOC_ARENA_MAX=4
MALLOC_MMAP_THRESHOLD_=131072 MALLOC_TRIM_THRESHOLD_=131072` di sana melakukan
hal yang sama. musl (Alpine) tidak punya setelan ini.

Worker-nya adalah unit yang sama dengan command lain; keduanya berhenti
dengan rapi saat `SIGTERM` setelah job yang sedang berjalan selesai:

```ini
# /etc/systemd/system/api-queue.service ([Unit]/[Install] seperti di atas)
[Service]
User=daravel
WorkingDirectory=/srv/api/current
ExecStart=/srv/api/current/bin/dartisan queue:work --max-time=3600
Restart=always
RestartSec=2
TimeoutStopSec=90

# /etc/systemd/system/api-schedule.service
[Service]
User=daravel
WorkingDirectory=/srv/api/current
ExecStart=/srv/api/current/bin/dartisan schedule:work
Restart=always
RestartSec=2
```

`--max-time` me-restart queue worker setiap jam, dan `dartisan queue:restart`
meminta worker yang sedang berjalan keluar setelah job-nya selesai (misalnya
di akhir deploy). Set `TimeoutStopSec` di atas durasi job terlama.

Worker juga berakhir, dengan exit code 1, bila sebuah job melewati `timeout`
dan masih bisa dijalankan lagi. Worker tidak menunggu dulu sebelum berakhir:
jeda antara dua start adalah urusan process manager. Pertahankan
`RestartSec=2`: dengan bawaan systemd yang 100 ms, worker yang berakhir lima
kali dalam 10 detik (misalnya karena job dengan timeout satu detik) tidak
dijalankan lagi sama sekali (`StartLimitBurst`). Di container pakai
`restart: unless-stopped` (Docker menunggu makin lama setiap kali worker cepat
berakhir) atau `restartPolicy: Always` di Kubernetes; `on-failure` tidak
menjalankan lagi worker yang berakhir karena `--max-time`, yang exit code-nya
0. Worker yang dijalankan saat store antreannya mati tidak berakhir: ia
bertanya lagi dengan jeda yang makin panjang.

Caddy mengakhiri TLS (sertifikat otomatis) dan mengompresi respons.
`/etc/caddy/Caddyfile`:

```caddyfile
api.example.com {
	encode zstd gzip
	reverse_proxy 127.0.0.1:8000 {
		health_uri /up
	}
}
```

Pertahankan `APP_HOST=127.0.0.1` (default) agar server hanya bisa dijangkau
melalui Caddy, dan percayai Caddy untuk header yang diisinya dengan
`TRUSTED_PROXIES=127.0.0.1` dan `TRUSTED_HEADERS=for,proto,host`. Untuk
memindahkan aplikasi Laravel endpoint demi endpoint di belakang Caddy yang
sama, lihat [Migrasi dari Laravel](migrating-from-laravel.md).

### Deploy tanpa jeda
<!-- sha256:13fcb0398370 -->

`systemctl restart` menghentikan server lama, baru kemudian menjalankan yang
baru. Di antaranya tidak ada yang listen di port itu, dan proxy menjawab `502`:
0,9 detik dalam pengukuran kami, yang menghilangkan 1.800 dari 60.000 request
pada 2.000 request per detik. Supaya tidak ada yang hilang, jalankan dua proses
di belakang proxy dan biarkan `SIGHUP` [menggantinya](#berganti-ke-rilis-baru).
Proses baru start di dua port lain, dan yang lama baru berhenti setelah yang
baru siap.

Ubah baris ini di `api.service`:

```ini
Environment=APP_PROCESSES=2 APP_ISOLATES=2 SHUTDOWN_DRAIN_DELAY=2s SHUTDOWN_TIMEOUT=25s
ExecReload=/srv/api/current/bin/server serve:swap
KillMode=mixed
```

`KillMode=mixed` mengirim `SIGTERM` saat unit dihentikan hanya ke supervisor,
yang menghentikan sendiri proses-prosesnya; bawaannya systemd mengirimnya juga
ke setiap proses itu.

Setiap proses punya pool dan store cache `process` sendiri, jadi `CACHE_STORE`,
`CACHE_LIMITER`, dan `QUEUE_UNIQUE_LOCK_STORE` harus menunjuk ke store bersama;
kalau tidak, server tidak mau start.

Proxy mencantumkan kedua pasang port dan hanya mengirim request ke proses yang
`/up/ready`-nya menjawab `200`. Di HAProxy:

```
backend api
    option httpchk
    http-check send meth GET uri /up/ready ver HTTP/1.1 hdr Host api.example.com
    default-server check inter 500ms fall 1 rise 1
    retries 3
    option redispatch
    server p0 127.0.0.1:8000
    server p1 127.0.0.1:8001
    server p2 127.0.0.1:8002
    server p3 127.0.0.1:8003
```

Start pertama dengan pengaturan ini masih berupa restart. Setelah itu, baris
terakhir deploy cukup me-reload server:

```bash
sudo systemctl reload api && sudo systemctl restart api-queue api-schedule
```

`reload` kembali setelah swap selesai, dan gagal bila swap itu di-rollback: log
menyebut alasannya, dan rilis lama tetap melayani
([Menunggu hasilnya](#menunggu-hasilnya)). Dengan konfigurasi HAProxy ini, swap pada 2.000 request per detik
tidak menghilangkan satu pun dari 60.000 request, di `dart:io` maupun di engine
native. Cara yang sama dengan Caddy ada di
[Berganti ke rilis baru](#berganti-ke-rilis-baru); yang itu tidak diukur.

#### Satu server di belakang nginx
<!-- sha256:d17f7da1dc8c -->

Satu proses dengan isolate-isolatenya tidak perlu proses kedua supaya bisa
di-swap, dan tidak perlu store bersama: `SERVER_SWAP=true`
([Satu proses yang bisa swap](#satu-proses-yang-bisa-swap)) menjalankan rilis
berikutnya di sampingnya, di `APP_PORT + 1`. Ubah baris ini di `api.service`:

```ini
[Service]
WorkingDirectory=/srv/api/current
ExecStart=/srv/api/current/bin/server
ExecReload=/srv/api/current/bin/server serve:swap
KillMode=mixed
Environment=SERVER_SWAP=true APP_ISOLATES=4 SHUTDOWN_DRAIN_DELAY=2s SHUTDOWN_TIMEOUT=25s
```

`KillMode=mixed` mengirim `SIGTERM` saat unit dihentikan hanya ke supervisor,
yang menghentikan sendiri servernya. `bin/server.dart` harus meneruskan
argumennya (`arguments: args`, [di atas](#menunggu-hasilnya)); kalau tidak,
`ExecReload` akan menjalankan server kedua.

`systemctl reload` menjalankan `ExecReload` sebagai user unit itu, menunggunya,
dan gagal bila perintah itu gagal. systemd memberinya waktu `TimeoutStartSec`
(bawaannya 90 detik): jaga nilainya di atas jumlah `SERVER_READY_TIMEOUT` dan
`SHUTDOWN_TIMEOUT` ditambah 12 detik.

nginx mencantumkan kedua port. `max_fails=0` mencegah nginx menyisihkan port yang
menganggur selama sepuluh detik, padahal saat itu rilis berikutnya mungkin sudah
satu-satunya yang ada di sana:

```nginx
upstream api {
    server 127.0.0.1:8000 max_fails=0;
    server 127.0.0.1:8001 max_fails=0;
    keepalive 64;
}

server {
    server_name api.example.com;
    # listen, ssl_certificate, ...

    # WebSocket: path milik Anda, /app/ dengan Reverb.
    location /app/ {
        proxy_pass http://api;
        proxy_http_version 1.1;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host $host;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_read_timeout 1h;
    }

    location / {
        proxy_pass http://api;
        proxy_http_version 1.1;
        proxy_set_header Connection "";
        proxy_set_header Host $host;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
    }
}
```

Koneksi ke port yang menganggur langsung ditolak, dan nginx mencoba port yang
satunya, juga untuk `POST`, karena belum ada yang terkirim. Setiap kali itu
terjadi nginx menulis satu baris di error log-nya
(`connect() failed (111: Connection refused)`). `PUT` atau `DELETE` yang sudah
terkirim lalu terputus saat drain bisa dikirim sekali lagi, ke rilis yang
satunya: nginx menganggap keduanya boleh diulang, `POST` dan `PATCH` tidak.

Kedua perubahan itu memerlukan satu kali restart: `sudo systemctl daemon-reload
&& sudo systemctl restart api`, lalu `sudo nginx -t && sudo systemctl reload
nginx`. Setelah itu script berikut di server men-deploy rilis yang dibawa
`rsync`, disebut dengan nama direktorinya:

```bash
#!/usr/bin/env bash
# /srv/api/deploy.sh 20261229101500
set -euo pipefail
cd "/srv/api/releases/$1"
before=$(readlink -f /srv/api/current)

# Program yang dijalankan supervisor: dua selama swap, lalu satu.
running() {
  ps -o args= --ppid "$(systemctl show --value -p MainPID api)" 2> /dev/null |
    grep -x '/srv/api/releases/[^/]*/bin/server' | sort -u || true
}

ln -sfn /srv/api/shared/.env .env
ln -sfn /srv/api/shared/storage storage
./bin/dartisan migrate

ln -sfn "$PWD" /srv/api/current
if ! sudo systemctl reload api; then
  # Biasanya rilis sebelumnya tetap melayani, tetapi yang baru mungkin sudah
  # mengambil alih tanpa jawaban: restart harus menemukan yang melayani.
  for _ in $(seq 60); do
    serving=$(running)
    [[ $serving == *$'\n'* ]] || break
    sleep 1
  done
  [[ $serving == /* && $serving != *$'\n'* ]] || serving=$before/bin/server
  ln -sfn "${serving%/bin/server}" /srv/api/current
  sudo journalctl -u api -n 30 --no-pager
  exit 1
fi
sudo systemctl restart api-queue api-schedule
```

`./bin/dartisan` ada di bundle yang di-build dengan `--with-cli`; tanpa itu,
jalankan migrasi dengan cara Anda sekarang, sebelum `current` dipindahkan.
Hilangkan baris terakhir bila queue dan scheduler tertanam di server.

**Jalan kembali** adalah script yang sama dengan nama rilis sebelumnya: server
di-swap ke rilis itu, dan tidak ada yang di-build. Migrasi tidak dibatalkan.
Rilis yang di-build dengan Daravel 1.35 atau yang lebih lama memerlukan restart
([Upgrade](upgrading.md#kembali-ke-135)).

Yang tidak bisa dilakukan dengan swap:

- **Migrasi yang tidak bisa diterima rilis sebelumnya.** Rilis itu melayani
  selama `migrate` berjalan, sampai yang baru siap, dan seterusnya setelah
  rollback. Tambahkan kolom di satu rilis, dan hapus yang tidak dibaca lagi di
  rilis berikutnya.
- **`APP_PORT`, `APP_ISOLATES`, dan pengaturan lain yang menentukan tempat dan
  ukuran server** ([di atas](#berganti-ke-rilis-baru)), serta perubahan apa pun
  di file unit: semuanya memerlukan `daemon-reload` dan restart. Begitu juga
  versi baru dari supervisor: yang berjalan tetap supervisor dari rilis saat
  unit itu dijalankan, sampai restart berikutnya.
- **`.env`** di sini adalah satu file untuk semua rilis. Proses baru membacanya
  seperti isinya saat itu, begitu juga rilis sebelumnya saat ia kembali atau
  saat salah satu prosesnya dijalankan ulang: pertahankan sebuah nilai sampai
  tidak ada rilis yang membutuhkannya.
- **Database SQLite di direktori rilis.** Rilis berikutnya punya direktori lain
  dan akan mulai dengan file lain. Simpan di `storage/`, atau sebut dengan path
  absolut.
- **Yang hidup di dalam proses**: WebSocket yang terbuka ditutup lalu tersambung
  lagi, dan store cache `process` mulai dari kosong.
- **Aplikasi kedua di port berikutnya.** Aplikasi ini memakai `APP_PORT` dan
  `APP_PORT + 1`: beri aplikasi yang lain 8010, misalnya.

nginx tanpa health check aktif tidak menanyai `/up/ready`. Rilis yang gagal start
tidak mendapat request, tetapi rilis yang listen dan tidak kunjung siap
(misalnya database-nya tidak terjangkau) mendapat sekitar separuhnya sampai
di-rollback, setelah `SERVER_READY_TIMEOUT`. HAProxy dan Caddy, yang
memeriksanya, tidak mengiriminya satu pun. Swap di belakang nginx tidak diukur.

#### Dua proses di satu port
<!-- sha256:db84543c8f8f -->

Dengan `DARAVEL_ENGINE=native` dan `core`-nya di Linux, proses baru milik user
yang sama bisa listen di port itu selagi yang lama masih melayani: jalankan
yang baru, tunggu sampai ia listen, lalu kirim `SIGTERM` ke yang lama. Dalam 12 serah terima
seperti itu pada 1.900 request per detik, tidak satu pun dari sekitar 205.000
request hilang. Proses Anda sendiri yang tidak sengaja listen di sana juga
diterima dengan cara yang sama, dan log memberi peringatan tentang itu. Ini baru
dicoba di Linux.

## Backup
<!-- sha256:019e50286f95 -->

`dartisan db:backup` menyalin database SQLite sementara server tetap
berjalan. Command ini memakai `VACUUM INTO` dari SQLite, yang menulis salinan yang
konsisten dan ringkas meskipun koneksi lain sedang menulis (menyalin file
dengan `cp` bisa menangkap tulisan yang baru setengah jadi), mengecek
salinannya dengan `PRAGMA integrity_check`, dan tidak pernah menimpa file:

```bash
dart run bin/dartisan.dart db:backup                  # storage/backups/database-<waktu>.sqlite
dart run bin/dartisan.dart db:backup --keep=14        # dan hapus semua kecuali 14 terbaru dari database ini
dart run bin/dartisan.dart db:backup --output=/mnt/backups/app.sqlite
```

`--keep` menghitung file yang bernama seperti backup baru itu, apa pun tanggal dan waktu di
namanya (`2027-01-02-020000`, `20270102T0200`, `02-01-2027`); angka lain adalah bagian dari
nama. Jadi backup database lain di direktori yang sama tetap ada.

Jadwalkan di `routes/console.dart`, lalu salin `storage/backups` keluar dari
server (object storage, mesin lain):

```dart
schedule.command('db:backup', ['--keep=14']).dailyAt('02:00');
```

Di PostgreSQL dan MySQL, command ini justru menjelaskan tool native-nya
(`pg_dump --format=custom`, `mysqldump --single-transaction`), yang mem-backup
server itu secara konsisten tanpa menghentikannya.

## Mode maintenance
<!-- sha256:4070ac862d47 -->

```bash
dart run bin/dartisan.dart down --retry=60 --with-secret   # mencetak path untuk bypass
dart run bin/dartisan.dart up
```

`down` menulis `storage/framework/down` dalam format Laravel, dan server yang
sedang berjalan menjawab `503 {"message": "Service Unavailable"}` (dengan
`Retry-After` dan `Refresh` bila diberikan) dalam satu detik, tanpa restart.
Route health (`/up`, `/up/ready`) dan `--except=/path` tetap bisa diakses;
entri `except` dicocokkan seperti di stub maintenance Laravel, tanpa garis
miring di kedua ujungnya dan dengan `*` untuk teks apa pun
(`--except='api/docs/*'`). Mengunjungi `/<secret>` memasang cookie
`daravel_maintenance` (ditandatangani HMAC, berlaku 12 jam, seperti di
Laravel) yang memungkinkan Anda memakai aplikasi selama mode maintenance.
`retry` atau `refresh` yang disimpan Laravel sebagai teks (`"15"`, atau
tanggal HTTP untuk `retry`) ikut dikirim; teks lain tidak. `redirect` dan
`template` Laravel tidak diterapkan. Jawaban ini tidak dicatat sebagai error
di log; reporter Anda (`withExceptions`) tetap menerimanya.

Worker queue dan scheduler ikut berhenti, seperti di Laravel (sejak 1.38.0;
sebelumnya hanya request):

- Worker (`queue:work`, yang tertanam di server, dan milik Horizon) tidak
  mengambil job baru. Prosesnya tidak berakhir: ia menunggu, memeriksa lagi
  setiap `--sleep`, dan melanjutkan setelah `up`. `down` tidak langsung
  diketahuinya: lihat di bawah. Dengan `--stop-when-empty` atau `--once`,
  `queue:work` berakhir tanpa mengambil job. `queue:work --force`, dan supervisor Horizon dengan
  `force: true`, tetap bekerja. Worker yang tertanam di server tidak punya
  setelan ini: aplikasi yang job-nya harus tetap dikerjakan selama down
  menjalankan `queue:work --force` di sampingnya.
- Task terjadwal yang jatuh tempo dilewati (`ScheduledTaskSkipped` dengan
  alasan `maintenance`), dan tidak disusulkan setelah `up`. Task dengan
  `evenInMaintenanceMode()` tetap berjalan. Task yang bertugas mengakhiri
  maintenance itu sendiri (`schedule.command('up')`) memerlukannya.

**`down` tidak menunggu job yang sedang berjalan, dan bukan sebuah lock.** Job
atau task yang sudah dimulai berjalan sampai akhir. Worker tidak mengambil job
baru setelah ia membaca bahwa aplikasi sedang down: satu atau dua detik
kemudian, selama queue dan maintenance store menjawab. Selama store itu tidak
menjawab ([Beberapa server](#beberapa-server)), yang berlaku adalah keadaan
terakhir yang diketahui worker, dan worker yang terakhir tahu aplikasi sedang
up terus mengambil job.

Pekerjaan yang tidak boleh bertemu dengan job yang sedang berjalan, misalnya
migrasi yang mengubah tabel yang sedang dipakai, mengharuskan worker
dihentikan. Daftar worker yang sibuk atau job yang sedang dipegang tidak bisa
menggantikannya: daftar itu bisa sudah berumur beberapa detik, dan sebuah job
bisa dimulai sesudahnya.

1. `dartisan down`.
2. Hentikan worker dan scheduler: service-nya lewat process manager, Horizon
   juga bisa dengan `dartisan horizon:terminate --wait`, dan yang tertanam
   bersama servernya. Masing-masing menunggu job yang sedang berjalan sampai
   batas waktunya (`TimeoutStopSec`, `HORIZON_SHUTDOWN_TIMEOUT`,
   `SHUTDOWN_TIMEOUT`), lalu memutus job yang lebih lama dari itu: atur batas
   itu di atas job terlama Anda. Worker yang sementara itu dijalankan lagi
   oleh process manager akan menunggu: ia membaca bahwa aplikasi sedang down,
   dan menganggapnya down bila tidak bisa membacanya.
3. Jalankan migrasi, jalankan lagi semuanya, lalu `dartisan up`.

`down` dan `up` mem-boot aplikasi, di root proyek meskipun dijalankan dari
direktori di bawahnya, untuk mengetahui di mana mode maintenance disimpan;
bila deploy yang rusak menggagalkan boot, hapus `storage/framework/down`
secara manual (driver file).

### Beberapa server
<!-- sha256:05d88c4bf48b -->

File itu ada di disk satu mesin. Dengan beberapa server (container,
instance yang di-autoscale), simpan mode maintenance di cache store yang
dipakai bersama, seperti `APP_MAINTENANCE_DRIVER=cache` di Laravel:

```dotenv
APP_MAINTENANCE_DRIVER=cache
APP_MAINTENANCE_STORE=redis   # tidak diisi atau kosong: CACHE_STORE
```

`APP_MAINTENANCE_STORE` yang tidak diisi berarti store default,
`CACHE_STORE`, sedangkan `config/app.php` skeleton Laravel memakai
`database`.

`down` di mesin mana pun lalu menyimpan payload yang sama di bawah key
Laravel, `illuminate:foundation:down`, setelah `CACHE_PREFIX` store itu,
tanpa kedaluwarsa, dan setiap server menjawab 503 dalam satu detik; `up`
menghapus key itu. Setiap isolate server membaca store paling banyak
sekali per detik; setelah pembacaan pertamanya ia membaca di latar
belakang, sehingga request tidak menunggu. Worker queue dan scheduler dalam
satu isolate membacanya bersama, sebelum sebuah job atau task, juga paling
banyak sekali per detik, dan memegang keadaan terakhir dengan cara yang sama
bila tidak bisa membacanya.
Store itu harus dipakai
bersama oleh server-server (`redis`, `database`, store `file` di storage
bersama): `down` dan `up` menolak store milik satu isolate atau satu proses
(`memory`, `process`), yang hidup
di proses command itu sendiri, dan boot di luar `APP_ENV=testing`
mencatat peringatan untuk keduanya. Nama store yang tidak dikenal
menggagalkan boot.

Bila store tidak bisa dibaca, atau tidak menjawab dalam lima detik, server
mempertahankan state yang terakhir
dibacanya: situs yang sedang down tetap down dan situs yang sedang up
tetap up. Server mencatat satu error sampai pembacaan berhasil lagi (lalu
sebuah notice). Server yang belum pernah membaca store, yang dijalankan
saat gangguan, menjawab sebagai down (503) sampai bisa membacanya: hanya
route health-nya yang tetap terbuka, karena `except` dan secret dari
payload belum diketahui. Middleware Laravel membaca store di setiap
request dan membiarkan error itu menggagalkan request tersebut. `down` dan
`up` mencetak `Failed to enter maintenance mode: ...` (atau `disable`) dan
keluar dengan kode 1 bila store gagal, seperti command Laravel.

Aplikasi Laravel melihat state yang sama bila keduanya memakai satu Redis
dengan `REDIS_PREFIX` dan `CACHE_PREFIX` yang sama (`cache.prefix` Laravel,
`laravel-cache-` untuk `APP_NAME` Laravel), dan `REDIS_SERIALIZER=php` agar
keduanya bisa membaca payload itu
([Redis](redis.md#bersama-laravel-di-redis-yang-sama)).

Pada store `database` yang berbagi tabel `cache` dan `CACHE_PREFIX` dengan
Laravel, dengan `APP_MAINTENANCE_DRIVER=cache` di kedua sisi, hanya satu arah
yang berfungsi. Daravel membaca apa yang ditulis `php artisan down`: ia ikut
down dengan opsi yang sama, sampai ada `up` di salah satu sisi. Secret-nya
satu untuk keduanya, cookie bypass-nya milik masing-masing aplikasi. Path yang
dikecualikan middleware Laravel dari maintenance mode (misalnya `api/*`)
termasuk dalam yang ditulisnya, jadi path itu tetap terbuka di Daravel juga.

Laravel tidak bisa membaca apa yang ditulis `dartisan down` di sana. Sampai
`dartisan up` dijalankan, semua yang menanyakan ke Laravel apakah ia sedang
down akan gagal: request, queue worker, dan tugas terjadwalnya, juga
`php artisan down` dan `php artisan up`. Jadi matikan keduanya dengan
`php artisan down`, atau pisahkan keduanya: store lain di
`APP_MAINTENANCE_STORE`, atau `CACHE_PREFIX` yang berbeda untuk masing-masing.
Dengan prefix saja, `cache:clear` di salah satu sisi tetap mengosongkan
seluruh tabel dan mengakhiri maintenance keduanya.

Entri yang ada tetapi tidak bisa dibaca, misalnya karena rusak, berarti down
tanpa opsi: tidak ada yang bisa melewatinya, hanya route health yang menjawab,
dan setiap isolate server mencatat satu peringatan di log. `dartisan up`
menghapusnya.

## Daftar periksa produksi
<!-- sha256:0caa80579fb2 -->

- `APP_ENV=production`, `APP_DEBUG=false` (boot gagal bila tidak, kecuali
  diizinkan secara eksplisit), dan `APP_KEY` 32 byte dari secret manager
  (server tidak mau start di produksi tanpanya; `migrate` dan perintah
  lain yang tidak melayani request tetap berjalan).
- Dengan `APP_URL` `https`, jangan pakai `SESSION_SECURE_COOKIE=false`:
  boot produksi akan mencatat peringatan dan `doctor --production` gagal.
  Bila tidak diisi, cookie sesinya Secure.
- `dart run bin/dartisan.dart doctor --production` mengecek konfigurasi,
  keterjangkauan database, `/metrics` yang terbuka untuk publik,
  `QUEUE_CONNECTION=sync`, dan lainnya; jalankan di entrypoint container.
- Endpoint health: `/up` (liveness) dan `/up/ready` (readiness). Setiap
  worker menjalankan pengecekan readiness paling banyak satu kali pada saat
  yang sama dan menjawab probe
  dalam satu detik berikutnya dari hasil itu, sehingga probe yang sering
  hanya memakan satu kali pengecekan per detik, bukan satu per probe.
  Pengecekan yang melewati timeout 2 detiknya gagal, tetapi tetap berjalan
  (`SELECT 1` memegang koneksi pool-nya sampai timeout database itu
  sendiri), dan tidak dimulai lagi sampai selesai, atau paling lama 30 kali
  timeout dan sedikitnya satu menit (`HealthChecker.abandonAfter`):
  database yang berhenti menjawab memegang satu koneksi di setiap worker,
  bukan satu lagi per probe, dan pengecekan yang tidak pernah selesai
  dimulai lagi setelah itu alih-alih membuat readiness gagal sampai server
  di-restart. Tanpa `APP_DEBUG`, body `/up/ready` tidak memuat apa yang dikatakan pengecekan
  yang gagal (host, connection string): itu masuk ke log.
- Pengecekan yang gagal menjawab `503`, kecuali bila tidak kritis: setelah
  pernah lolos di salah satu isolate server itu, jawabannya tetap `200` dengan
  `"status": "degraded"` dan pengecekannya ditandai `"critical": false`.
  Pakai ini untuk layanan yang dipakai bersama oleh semua instance dan tidak
  mutlak diperlukan request: `503` dari semuanya sekaligus tidak menolong
  siapa pun. Pengecekan cache di Redis dan Redis itu sendiri bekerja seperti
  ini ([Redis](redis.md#konfigurasi)); pengecekan buatan sendiri kritis
  kecuali dinyatakan lain: `CallbackHealthCheck('search', ping, critical:
  false)` di `withHealthChecks`, atau class yang mengimplementasikan
  `LeveledHealthCheck`. Pasang alert pada metrik `health_check_up`, yang
  memuat keduanya.
- Jalankan `queue:work` dan `schedule:work` sebagai proses terpisah.
- Beberapa replika: `APP_CLUSTERED=true`, dengan `CACHE_STORE`,
  `CACHE_LIMITER`, dan `QUEUE_UNIQUE_LOCK_STORE` di `database` atau Redis
  ([Beberapa replika](#beberapa-replika)); satu instance:
  `APP_CLUSTERED=false`.
- File yang terbuka: batas yang jauh di atas jumlah koneksi yang diterima
  server sekaligus (`LimitNOFILE` di systemd, `--ulimit nofile` atau
  `ulimits` di Docker); bawaan keduanya bisa 1024.
- Log: `LOG_STACK=json` untuk log terstruktur; secret di-redaksi: nilai di
  bawah key `LOG_REDACT` (apa pun huruf besar/kecil dan `-`/`_`-nya, seperti
  `X-Api-Key`) di setiap map, list, dan set pada context, serta di `Headers`;
  nilai yang tidak bisa dibaca ditandai, dan pencatatan log tidak pernah
  melempar atau macet karenanya. Karakter kontrol (juga DEL, C1, dan pemisah
  baris Unicode) ditulis sebagai escape, di console maupun di baris JSON,
  sehingga satu entri log tetap satu baris.
