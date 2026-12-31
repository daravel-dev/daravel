<!-- source: dartisan.md -->
<!-- sha256:c15d673451db -->
# dartisan

`dartisan` adalah `artisan`-nya Daravel. Pasang sekali, lalu pakai di proyek
mana pun:

```bash
dart pub global activate dartisan_cli
dartisan new blog                       # atau --template=minimal
cd blog && dartisan migrate --seed && dartisan serve --watch
```

Di dalam proyek, `dartisan` global menjalankan CLI milik proyek itu,
`bin/dartisan.dart`, yang mengenal aplikasi Anda dan command buatan Anda
(`bootstrap/commands.dart`). `dartisan <command> --help` menampilkan opsi
sebuah command.

## Proyek
<!-- sha256:6bc9be98d647 -->

| Command | Fungsinya |
| :-- | :-- |
| `about` | Versi, environment, driver, dan path |
| `doctor [--production]` | Mengecek konfigurasi, database, storage, port, engine HTTP ("Native"), dan apakah ada singleton yang [mengambil milik satu request](architecture.md#service-container), di proyek atau di build bundle: jalankan di direktori bundle; di sana hanya pengecekan source tree (`package_config.json`) yang dilewati, lihat [Deployment](deployment.md#vps-dengan-systemd-dan-caddy) |
| `doctor --live [--url] [--token] [--queues] [--json]` | Meminta server yang berjalan di mesin ini mendiagnosis dirinya sendiri (`DOCTOR_LIVE_TOKEN`): memori, readiness, pool database, queue, lag event loop dan error terakhir setiap isolate, lihat [Operasional](operations.md#bertanya-ke-server-yang-berjalan-doctor---live) |
| `profile <METHOD> <path> [--times] [--header] [--as] [--json-body] [--json] [--force]` | Ke mana waktu satu route habis: query, CPU per fungsi, waktu menunggu, lihat [Performa](performance.md#ke-mana-waktu-satu-route-habis) |
| `key:generate [--show] [--force]` | Menulis `APP_KEY` baru |
| `env:encrypt`, `env:decrypt`, `env:obfuscate` | File `.env` terenkripsi, lihat [Konfigurasi](configuration.md) |
| `adopt <laravel-path> [--check]` | Berbagi database dan kunci dengan aplikasi Laravel, lihat [Migrasi dari Laravel](migrating-from-laravel.md) |
| `down [--secret] [--with-secret] [--retry] [--refresh] [--status] [--except]`, `up` | Mode maintenance, lihat [Deployment](deployment.md#mode-maintenance) |
| `stub:publish` | Menyalin template generator ke `stubs/` |
| `check [--fix [--force]] [--json] [--no-tests]` | Semua yang harus dilewati sebuah perubahan, lihat [di bawah](#memeriksa-perubahan) |
| `lint [--json] [--enable=rule] [--disable=rule] [--fix [--dry-run] [--force]]` | Rule `daravel_lints` dan pengecekan registry; rule opt-in dari `diagnostics:` di `analysis_options.yaml`. `--fix` menerapkan fix yang ditawarkan rule (quick fix editor), memformat berkas yang diubahnya, dan membatalkan berkas yang rusak karena fix; `--dry-run` mencetak perubahannya; tanpa `--force` ia menolak berkas dengan perubahan yang belum di-commit, atau proyek di luar git |
| `security:audit [--target] [--format=terminal\|json\|sarif] [--output] [--severity] [--only] [--json-path]` | Audit black-box server yang sedang berjalan untuk kesalahan deployment, lihat [Keamanan](security.md#mengaudit-server-yang-sedang-berjalan) |
| `mcp:serve [--allow-write]`, `mcp:install` | Konteks proyek untuk agen AI coding lewat MCP, lihat [di bawah](#agen-ai-coding-mcp) |
| `upgrade [--check] [--to] [--no-global] [--no-get]`, `self-update` | Memindahkan proyek dan CLI global ke sebuah rilis, lihat [di bawah](#upgrade) |
| `pub:list [--json]`, `pub:search <kata> [--online]`, `pub:add <paket...> [--yes] [--no-get]` | Mencari dan memasang paket first-party, lihat [di bawah](#paket) |
| `--version` (`-V`) | Versi CLI atau, di dalam proyek, versi framework-nya |

### Memeriksa perubahan
<!-- sha256:e7659ba686d7 -->

`dartisan check` menjalankan semua yang harus dilewati sebuah perubahan,
dengan urutan ini, dan keluar dengan kode 0 hanya bila setiap langkah lolos:

| Langkah | Yang dijalankan |
| :-- | :-- |
| `request:sync`, `model:sync` | Input bertipe form request dan anggota bertipe model masih mutakhir (`--check` dari tiap command) |
| `lint` | Rule dan pengecekan registry dari `dartisan lint` |
| `format`, `analyze` | `dart format` (tidak ada yang ditulis) dan `dart analyze --fatal-infos` |
| `names:sync` | `lib/app/names.dart` masih mutakhir |
| `test` | `dart test`; `--no-tests` melewatinya |

```text
request:sync  passed   0.3s
model:sync    passed   6.1s
lint          passed   0.2s
format        failed   0.1s
  lib/app/http/controllers/post_controller.dart: not formatted
  Fix: dart format .
analyze       passed   3.0s
names:sync    skipped  no lib/app/names.dart (dartisan names:sync writes it from the routes)
test          passed   9.4s

Check failed: format.
```

Langkah yang tidak berlaku dilewati, beserta alasannya: proyek tanpa form
request, database yang belum punya tabel untuk model (jalankan
`dartisan migrate` dulu), atau kode yang tidak bisa dikompilasi, yang
dilaporkan `analyze` dan akan menghentikan `names:sync` serta test. Langkah
yang dilewati tidak menggagalkan pemeriksaan. Begitu satu model sudah punya
tabel, model yang belum punya membuat `model:sync` gagal, dan tabelnya
disebut: jalankan `dartisan migrate`, atau periksa `table:` di model itu.
(Model tanpa region `<dartisan:accessors>`, atau dengan `connection:` sendiri,
hanya disebut dan tidak menggagalkan.)
`names:sync` membandingkan dengan route di environment mesin ini, jadi
jalankan pemeriksaan dengan `APP_ENV` yang sama di mana pun.

`--fix` menjalankan perbaikan yang aman untuk langkah yang gagal, lalu
memeriksanya lagi: ketiga command sync, `lint --fix`, dan `dart format`. File
dengan perubahan yang belum di-commit tidak pernah diubah, begitu juga apa pun
di luar work tree git, karena `git checkout` tidak bisa membatalkannya:
langkah itu tetap gagal, tidak ada bagiannya yang ditulis, dan barisnya
menyebut file-file tersebut. Commit atau stash dulu, atau tambahkan `--force`
untuk tetap mengubahnya. Yang ditulis langkah sebelumnya dalam run yang sama
tidak dihitung. `dart fix` mengubah kode yang Anda tulis, jadi ia hanya
disebut di temuan dan tidak dijalankan.

`--json` mencetak satu dokumen untuk skrip dan agen AI:

```json
{
  "passed": false,
  "durationMs": 19100,
  "steps": [
    {
      "step": "format",
      "status": "failed",
      "durationMs": 143,
      "findings": [
        {
          "file": "lib/app/http/controllers/post_controller.dart",
          "line": null,
          "message": "not formatted",
          "fix": "dart format ."
        }
      ]
    }
  ]
}
```

`status` berisi `passed`, `failed`, atau `skipped`. Sebuah langkah juga
punya `note` bila ada yang perlu dijelaskan (misalnya alasan dilewati) dan
`"fixed": true` bila `--fix` memperbaikinya. `fix` berisi null bila tidak ada
command yang memperbaiki temuan itu.

`dartisan` global menjalankan pemeriksaan ini tanpa mengompilasi aplikasi,
sehingga kode yang tidak bisa dikompilasi menjadi temuan dengan file dan
barisnya. File CI proyek baru menjalankan `dart run bin/dartisan.dart check`
setelah `cp .env.example .env` dan `migrate`.

### Paket
<!-- sha256:dbf5d2dae3d8 -->

`dartisan pub:add` (alias `install`) memasang paket first-party dan
menyambungkannya: dependency di `pubspec.yaml`, pemanggilan `.with*()` di
`bootstrap/app.dart`, migration dan command di registry, serta
pengaturannya di `.env.example` (tidak pernah di `.env`). Paket database
dan Redis menjalankan `db:install` dan `redis:install`.

```bash
dartisan pub:list                  # paket first-party dan yang sudah terpasang
dartisan pub:search permission     # berdasarkan nama, alias, atau deskripsi
dartisan pub:search excel --online # juga pub.dev
dartisan pub:add rbac activitylog  # beberapa sekaligus; rbac adalah alias permission
```

Nama harus cocok persis dengan paket atau alias: `daravel_…` yang salah
ketik berhenti dengan "Did you mean …?". Nama lain dianggap paket pub.dev,
juga alias yang salah ketik: paketnya dipasang lewat `dart pub add` setelah
Anda konfirmasi, atau langsung dengan `--yes`. Tanpa
terminal, `pub:add` tidak pernah bertanya: nama yang ambigu keluar dengan
kode 64. Proyek yang memakai checkout lokal (`dartisan new --path-deps`
atau `--path`) mengambil paket dari checkout yang sama, termasuk paket
database dan Redis (`db:install`, `redis:install`).

### Upgrade
<!-- sha256:792a09ab65b4 -->

`dartisan upgrade` memindahkan proyek ke rilis terbaru di pub.dev: semua
paket Daravel di `pubspec.yaml` (`daravel`, `dartisan_cli`, `daravel_test`,
`daravel_lints`, dan paket driver) dipindahkan ke versi itu, lalu
`dart pub upgrade` dijalankan, dan versi yang sama dari `dartisan` global
diaktifkan. Caret atau rentang menjadi `^<versi>`; paket yang di-pin ke
versi eksak (`daravel: 1.28.2`) tetap di-pin, ke `<versi>`, sehingga
proyek yang tidak menyimpan `pubspec.lock` di git men-deploy versi yang
sudah diuji. Paket dari git atau path, serta constraint yang dibagi lewat
alias YAML atau ditulis sebagai block scalar, tidak diubah dan disebut
namanya; paket tanpa constraint dan `dependency_overrides` tidak diubah.

Sebuah rilis sampai di pub.dev paket demi paket. Sebelum menulis apa pun,
`upgrade` menanyakan ke pub.dev setiap paket yang akan dipindahkannya (dan
`dartisan_cli`, kecuali dengan `--no-global`) pada versi target; bila ada
yang belum tersedia, paket itu disebut dan tidak ada yang diubah, jadi coba
lagi sebentar kemudian. Bila `dart pub upgrade` gagal, `pubspec.yaml` dan
`pubspec.lock` dikembalikan seperti semula.

```bash
dartisan upgrade --check        # versi terpasang dan terbaru, tidak ada yang berubah
dartisan upgrade                # rilis terbaru
dartisan upgrade --to=1.8.1     # versi tertentu
dartisan self-update            # hanya dartisan global
```

Versi ditanyakan ke tempat `dart pub` mengambil package: server di
`PUB_HOSTED_URL` bila diisi (mirror milik Anda; sejak 1.35.0), selain itu
pub.dev.

`dartisan` global menjalankan keduanya sendiri, jadi keduanya juga bekerja
di proyek yang CLI-nya lebih tua dari command ini. Baca
[changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md)
sebelum pindah ke versi minor baru.

Setelah selesai, `upgrade` menampilkan apa yang perlu dilihat di proyek
sebelum deploy, misalnya berkas yang menyebut API yang dihapus versi baru,
untuk 1.37 berkas yang memanggil `truncate()` dan migration yang key-nya tidak dibuat,
atau untuk 1.38 mailable di queue yang menyebut queue-nya dan skrip deploy dengan
`dartisan down` (sejak 1.38.0 ia juga membaca skrip shell, berkas CI dan container,
unit, dan berkas `.env`). Yang ia ketahui adalah catatan versinya sendiri: jalankan
`dartisan self-update` dulu untuk mendapat catatan rilis terbaru. Lalu
`dart fix --apply` membuat perubahan yang mekanis, dan `dart analyze`
menemukan sisanya.

## Serve, test, dan build
<!-- sha256:c8901f0dec8f -->

| Command | Fungsinya |
| :-- | :-- |
| `serve [--watch] [--isolates=N] [--embed-queue] [--embed-scheduler]` | Server HTTP; `--watch` melakukan hot reload |
| `test [--conformance] [--security] [--coverage]` | Menjalankan test |
| `build [--with-cli] [--include <path>] [--docker [--distroless]] [--no-sqlite] [--target-os] [--target-arch]` | Bundle native di `build/server/bundle`; `--include` menyalin file run-time (`public`, SQL, ...) ke dalamnya, lihat [Deployment](deployment.md#2-kompilasi-native-bundle); opsional `Dockerfile` (`--distroless`: tanpa shell, non-root, lihat [Deployment](deployment.md#docker)); `--no-sqlite` tidak menyertakan library SQLite (aplikasi PostgreSQL/MySQL); `--target-os=linux` (dan `--target-arch=x64` atau `arm64`) mem-build untuk mesin lain, lihat [Deployment](deployment.md#build-di-satu-os-jalankan-di-os-lain) |
| `route:list` | Tabel route |
| `route:explain <METHOD> <path> [--host] [--json]` | Mengapa sebuah request cocok dengan sebuah route, meleset (`404`, `405`) atau menjalankan middleware yang dijalankannya, tanpa server ([Routing](routing.md#menjelaskan-sebuah-request)) |
| `openapi:generate [--output]` | OpenAPI 3.1 dari route dan metadata yang dideklarasikan |
| `api:breaking --against=<ref\|file> [--allow] [--strict] [--json]` | Perubahan API yang merusak client yang dibuat untuk versi lama; exit 1 bila ada, 2 bila tidak bisa membandingkan ([Client Flutter](flutter-client.md#aplikasi-versi-lama)) |
| `client:flutter [--output] [--package-name] [--prefix] [--state] [--watch]` | Paket client Dart/Flutter bertipe dari route, dengan rule validasi milik server ([Client Flutter](flutter-client.md)) |

## Database
<!-- sha256:539217a1f972 -->

| Command | Fungsinya |
| :-- | :-- |
| `migrate [--seed [--force]]`, `migrate:status` | Migrasi (seeding ditolak di produksi tanpa `--force`) |
| `migrate:rollback [--step=N] [--force]`, `migrate:reset [--force]` | Membatalkan batch terakhir, atau dengan `--step` N migration terakhir seperti di Laravel, atau semuanya (ditolak di produksi tanpa `--force`) |
| `migrate:fresh [--seed] [--force]` | Menghapus semua tabel lalu migrasi lagi (ditolak di produksi tanpa `--force`) |
| `db:seed [--class] [--force]` | Menjalankan seeder (ditolak di produksi tanpa `--force`) |
| `db:show`, `db:table <table> [--limit]` | Tabel, kolom, dan baris |
| `db:install <driver> [--no-get]` | Menambahkan paket driver (`sqlite`, `pgsql`, `mysql`, `mariadb`) dan mendaftarkannya ([Database](database.md#driver-dan-koneksi)) |
| `redis:install [--docker] [--server=valkey\|redis] [--no-get]` | Menambahkan daravel_redis, mendaftarkan `.withRedis()` beserta command-nya, mendokumentasikan key `.env`-nya, dan dengan `--docker` sebuah service Valkey ([Redis](redis.md)) |
| `db:transfer --from --to [--dry-run] [--truncate] [--tables] [--no-migrate]` | Menyalin data ke database lain, setelah lebih dulu memigrasinya ([Database](database.md#menyalin-data-antar-database)) |
| `schema:diff [--connection] [--scratch] [--tables] [--force]` | Membandingkan skema yang dibangun migrasi dengan sebuah database; keluar dengan kode 1 bila ada perbedaan, 2 bila tidak bisa berjalan ([Database](database.md#membandingkan-migrasi-dengan-database)) |
| `db:backup [--output] [--keep=N]` | Backup database SQLite saat server berjalan ke `storage/backups` (lihat [Deployment](deployment.md#backup)) |
| `tinker "<expression>"` | Mengevaluasi ekspresi Dart di aplikasi yang sudah di-boot |
| `model:sync [Model...] [--typed-ids] [--check] [--boot] [--reset-regions]` | Membangkitkan ulang accessor bertipe sebuah model dari tabelnya, dan mengisi region `<dartisan:statics>` yang kosong, tanpa mengompilasi aplikasi (`--boot`: lewat aplikasi); `--typed-ids` mengikutsertakan model yang disinkronkan ke ID bertipe, dipertahankan run berikutnya, dan memberi tipe foreign key ke model itu ([Database](database.md#id-bertipe-opt-in)) |
| `request:sync [Request] [--check]` | Menulis ulang input bertipe (region `<dartisan:input>`) form request dari konstanta `Field`-nya; `--check` keluar dengan kode 1 bila ada yang usang, dan keduanya keluar dengan kode 1 selama ada `Field` tanpa getter ([Validasi](validation.md#input-bertipe)) |
| `names:sync [--check] [--boot]` | Menulis `lib/app/names.dart` (pembangun URL `Routes.*`, `RouteNames`, `Abilities`, `RateLimiters`, `Guards`, `Disks`, `Connections`) dari aplikasi yang di-boot untuk inspeksi, tanpa koneksi (`--boot`: boot penuh) ([Routing](routing.md#fitur-route)) |
| `model:show <Model> [--json]` | Tabel, atribut (tipe, cast, fillable, hidden), dan relasi sebuah model, dari `bootstrap/models.dart` |

## Queue dan penjadwalan
<!-- sha256:4283aef191a5 -->

| Command | Fungsinya |
| :-- | :-- |
| `queue:work [--queue] [--tries] [--max-time] [--memory] [--stop-when-empty] [--force]` | Memproses job; berhenti setelah job yang sedang berjalan saat `SIGTERM`; `--memory=128` menghentikannya (exit code 12) begitu memakai sebanyak itu MB; menunggu selama [mode maintenance](deployment.md#mode-maintenance), kecuali dengan `--force` |
| `queue:failed`, `queue:retry`, `queue:forget`, `queue:flush`, `queue:prune-failed [--hours=24]` | Job yang gagal; `queue:prune-failed` menghapus job yang gagal lebih dari `--hours` jam yang lalu ([Queue](background.md#memangkas-job-gagal-dan-batch)) |
| `queue:prune-batches [--hours=24] [--unfinished=N] [--cancelled=N]` | Menghapus baris lama `job_batches` milik Laravel: batch yang sudah selesai, dan dengan opsinya batch yang belum selesai dan yang dibatalkan ([Queue](background.md#memangkas-job-gagal-dan-batch)) |
| `queue:clear`, `queue:pause`, `queue:continue`, `queue:restart` | Kendali queue |
| `schedule:work`, `schedule:run`, `schedule:list`, `schedule:clear-cache`, `schedule:interrupt` | Scheduler; `schedule:clear-cache` melepas lock `withoutOverlapping` yang tertinggal; `schedule:interrupt` menghentikan pengulangan sub-menit dari run yang sedang berjalan |
| `cache:clear [--locks]`, `cache:prune-expired [store]`, `storage:link`, `static:hash`, `coordinator:stats [--url] [--token] [--json]` | Cache (lock tetap ada kecuali dengan `--locks`; entri kedaluwarsa dari store `database` dan `file`, lihat [Cache](background.md#cache)), link storage publik, versi file statis ([Respons](responses.md#file-statis)), coordinator server yang sedang berjalan beserta saran ([Operasional](operations.md#yang-dipantau)) |

## Generator
<!-- sha256:9f043e1f2fb5 -->

`make:model [-m -f -s -c -p -r --api --all --path]`, `make:migration`,
`make:seeder`, `make:factory`, `make:controller [--api --resource --model]`,
`make:request`, `make:middleware`, `make:job`, `make:policy`, `make:event`,
`make:listener`, `make:resource`, `make:rule`, `make:mail`,
`make:notification`, `make:observer --model=<Model>`, `make:query-filter`
(daravel_teorion), `make:provider`, `make:command`, `make:test`, dan
`make:e2e`. Masing-masing menulis file dari template dan menambahkannya ke
registry-nya di `bootstrap/`, bila ada: untuk itu `make:policy` membutuhkan
`--model`, dan `make:listener` membutuhkan `--event`.

`dartisan` global menjalankannya, juga `stub:publish`, di `dartisan_cli`
milik proyek tanpa mengompilasi aplikasi Anda. Karena itu generator selesai
dalam sekitar satu detik (run pertama mengompilasi CLI-nya) dan tetap bisa
dipakai saat aplikasi sedang tidak bisa dikompilasi. Tanpa `dartisan` global,
`dart run dartisan_cli:dartisan make:policy ...` melakukan hal yang sama;
`dart run bin/dartisan.dart make:policy ...` mengompilasi aplikasi setiap
kali.

Model bisa disimpan di dalam folder. `make:model Billing/Invoice` menulis
`lib/app/models/billing/invoice.dart`, seperti Laravel menulis
`app/Models/Billing/Invoice.php`, dan `make:model Payment
--path=lib/app/billing/models` menulis ke folder models milik sebuah modul.
Setiap folder `models` di bawah `lib/app` ikut dihitung: `model:sync`
menyinkronkan model di masing-masing folder dan meng-import typed id dari folder
lain secara relatif terhadap file-nya, pemeriksaan registry `dartisan lint`
meminta setiap model ada di `bootstrap/models.dart` berdasarkan path-nya, dan
`string_column_name` membaca kolomnya. Generator lain menemukan model di mana
pun letaknya (`make:policy InvoicePolicy --model=Invoice`). Job di folder `jobs`
milik sebuah modul (`lib/app/billing/jobs`) diperiksa terhadap
`bootstrap/jobs.dart` dengan cara yang sama. Nama folder dicocokkan persis
seperti tertulis, termasuk huruf besar-kecilnya (`lib/app/Models` bukan folder
models), dan `--path` harus tetap di dalam proyek: `..` yang mengarah ke luar
ditolak. Satu nama class adalah satu model di seluruh proyek, karena registry
dan barrel meng-import setiap model: `make:model` menolak class yang sudah
dideklarasikan folder models lain, serta `model:sync` dan pemeriksaan registry
melaporkan dua file yang mendeklarasikan class yang sama. Stub milik proyek
meng-import model dengan `import '{{ modelImport }}';`; stub dengan
`{{ modelFile }}` setelah `app/models/` juga mendapat path yang bersih ke model
milik sebuah modul.

## Agen AI coding (MCP)
<!-- sha256:c0e5d4815811 -->

`dartisan mcp:serve` adalah server [Model Context
Protocol](https://modelcontextprotocol.io) lewat stdio, padanan Laravel
Boost di Daravel. Server ini mem-boot aplikasi proyek, sehingga agen melihat
aplikasi sebagaimana adanya, bukan tebakan:

| Tool | Menjawab dengan |
| :-- | :-- |
| `about` | Versi Daravel dan Dart, environment, driver |
| `routes` | Method, URI, nama, action, middleware, rule validasi beserta JSON Schema-nya, respons yang didokumentasikan |
| `schema` | Tabel beserta jumlah kolom dan baris, atau kolom satu tabel |
| `models` | Model yang terdaftar beserta relasinya, atau atribut, key, dan relasi satu model |
| `db_query` | Satu statement `SELECT`/`WITH`/`EXPLAIN`, paling banyak 100 baris secara default; selalu di-rollback, read-only di level database (SQLite `query_only`, PostgreSQL `READ ONLY`, MySQL dan MariaDB `START TRANSACTION READ ONLY`) dan dihentikan setelah 10 detik (kecuali `EXPLAIN` di MySQL, yang batasnya hanya berlaku untuk `SELECT`); `GET_LOCK` ditolak di MySQL dan MariaDB. Pada database bersama, beri koneksinya user yang hanya bisa membaca |
| `read_logs`, `last_error` | Record terbaru dari file log (`LOG_STACK` dengan `daily` atau `single`), atau error terbaru |
| `conventions` | Registry dan generator, model, query, validasi, waktu, format Laravel yang dikunci, test dan pemeriksaan; kodenya dikompilasi dan diuji bersama framework |
| `docs_search` | Bagian paling relevan dari panduan ini, untuk versi yang terpasang. Bila tidak ada bagian yang memuat semua kata dari query, bagian yang paling dekat, masing-masing dengan kata yang tidak dimuatnya di bawah `missing`. Bagian yang panjang dipotong di tempat query cocok |
| `run_command` | Menjalankan command dartisan (hanya dengan `--allow-write`) |

Server ini read-only kecuali dijalankan dengan `--allow-write`. Bahkan
dengan itu, `run_command` hanya menawarkan daftar tetap, dibaca dengan cara
dartisan sendiri membaca baris perintah (termasuk flag global, `--` dan
alias):

- selalu: `about`, `doctor`, `list`, `help`, `route:list`,
  `route:explain`, `route:diff`, `model:show`, `db:show`, `db:table`,
  `migrate:status`, `schedule:list`, `queue:failed`, `security:audit`,
  semua `make:*`, `model:sync`, `request:sync`, `names:sync`,
  `openapi:generate`, `stub:publish`, `lint`, dan `migrate` (tanpa `--seed` bila `APP_ENV=production`);
- di luar production: `test` dan `check` (test memakai database yang
  dipilih setup-nya),
  `migrate:fresh`, `migrate:reset`, `migrate:rollback`, `db:seed`,
  `cache:clear`, `storage:link`, `queue:retry`, `queue:forget`.

Option yang membawa command yang ditawarkan keluar dari proyek ditolak:
`route:diff --laravel` (menjalankan `php`; pakai `--laravel-json`) dan
`security:audit --target` (yang diaudit adalah `APP_URL`). `doctor --token`
juga ditolak: rahasia yang diberikan dalam tool call berakhir di transkrip,
dan `doctor --live` membaca `DOCTOR_LIVE_TOKEN` dari `.env`. Path yang dibaca
atau ditulis command yang ditawarkan (`openapi:generate --output`,
`security:audit --output`, `route:diff --laravel-json`, berkas yang
diberikan ke `test`) diselesaikan, termasuk link, dan harus tetap di dalam
proyek. Yang ditolak: path yang berupa link, path dalam bentuk yang dibaca
Windows di tempat lain (`C:nama`, `\\server\share`, `:` di dalam nama, nama
perangkat seperti `CON`, nama yang berakhir titik atau spasi), dan, untuk
`--output`, berkas yang sudah ada (selain keluaran bawaan command itu).
Command lalu dijalankan dengan baris perintah yang dibaca dan diperiksa
`run_command`, dengan path yang sudah diselesaikan, tidak pernah dengan teks
dari client. Dua batas: berkas yang ditulis command di tempat tetapnya
sendiri (`make:*`, `stub:publish`, `names:sync`) mengikuti link yang sudah
ada di proyek, dan link yang dibuat di antara pemeriksaan dan penulisan
tidak terlihat.

Command lain ditolak, termasuk command proyek Anda sendiri. Buka satu
command dengan `mcp:serve --allow-write --allow-command=<nama>` (ulangi
untuk command lain) di `.mcp.json`. Command yang berjalan lama (`serve`,
`mcp:serve`, `tinker`, `queue:work`, `schedule:work`) tidak bisa dibuka.
Dengan `APP_ENV=production`, command yang mengubah data atau deployment juga
tidak bisa dibuka (`db:restore`, `db:transfer`, `db:replicate`, `schema:diff`,
`queue:flush`, `queue:prune-batches`, `queue:prune-failed`, `queue:clear`,
`key:generate`, `env:decrypt`, `env:encrypt`, `down`, `up`, dan daftar di
luar production). Deskripsi tool
menyebut apa saja yang ditawarkan. Proses dartisan yang dijalankan
`run_command` memeriksa lagi dengan konfigurasi yang ia boot sendiri,
sehingga `.env` yang diubah ke production setelah server berjalan tetap
menolak command tersebut. Tetap jalankan ulang server supaya daftar yang
ditawarkan benar. Pesan protokol memakai stdout; log masuk ke stderr.
Permintaan lain tetap dijawab selama sebuah command berjalan. Command berjalan
satu per satu, dan yang dibatalkan klien sebelum gilirannya tidak dijalankan;
yang sudah berjalan tidak dihentikan, dan command yang macet menahan command
sesudahnya sampai Anda mengakhirinya.

Paket menambahkan tool lewat command yang mereka daftarkan: command yang
merupakan `McpToolSource` membawa `McpTool`-nya. Dengan `redisCommands` di
`bootstrap/commands.dart`, agen mendapat `redis_inspect` (isi sebuah key,
atau key dari sebuah pola; nilainya disembunyikan di production). Tool yang
menulis hanya ditawarkan dengan `--allow-write`.

`dartisan mcp:install` menyiapkan proyek untuk agen, seperti
`boost:install` dari Laravel:

```bash
dart run bin/dartisan.dart mcp:install                          # .mcp.json + AGENTS.md
dart run bin/dartisan.dart mcp:install --guidelines=CLAUDE.md   # pedoman di file lain
dartisan new blog --mcp                                         # sama, untuk proyek baru
```

`dartisan new` juga menulis `AGENTS.md` tanpa `--mcp`, dengan konvensi yang
sama dan alamat server MCP panduan ini; `mcp:install` kelak menambahkan
server milik proyek itu sendiri dan memperbarui bagian tersebut.

Command ini menambahkan server `daravel` ke `.mcp.json` (server lain
dipertahankan; `--force` mengganti entri `daravel` yang sudah ada) dan
menulis konvensi Daravel di antara penanda `<!-- daravel:guidelines -->` di
`AGENTS.md`. Menjalankannya lagi setelah upgrade memperbarui bagian itu dan
membiarkan sisa file.

Server dijalankan lewat `tool/dartisan_mcp.dart`, launcher yang ditulis
`mcp:install`. `dart run bin/dartisan.dart` mengompilasi seluruh CLI dan
menjalankan build hook setiap kali start, yang di Windows bisa memakan
beberapa menit, melewati batas waktu koneksi client MCP. Launcher hanya
mengimpor `dart:io`, jadi `dart tool/dartisan_mcp.dart` adalah perintah
yang sama di Windows, Linux, dan macOS, dan `.mcp.json` yang di-commit
berjalan di setiap mesin. Launcher menjalankan `mcp:serve` dari binary
yang dibuat `dart build cli` dari `bin/dartisan.dart` di
`.dart_tool/dartisan_mcp/`: sekitar satu detik.

Bila `pubspec.yaml`, `pubspec.lock`, atau file Dart di `bin`, `bootstrap`,
`config`, `database`, `lib` atau `routes` berubah sejak build terakhir
dimulai, build itu tetap langsung melayani, karena sebuah build (setengah
menit atau lebih) lebih lama daripada waktu tunggu client untuk server-nya.
Build baru dimulai di background, dengan output-nya di
`.dart_tool/dartisan_mcp/build.log`, dan start berikutnya memakainya.
Sampai saat itu, server melaporkan route dan model dari build terakhir.
Hanya start pertama, saat belum ada build sama sekali, yang menunggu build.
Hanya satu build yang berjalan pada satu waktu, berapa pun client yang
start: client yang start selama build pertama menunggunya, dan build di
background mengalah pada build yang sudah berjalan. Dependency path di luar
proyek tidak dipantau: setelah mengubahnya, jalankan
`dart tool/dartisan_mcp.dart --build`, yang langsung mem-build dan
menunggunya. Folder yang tidak bisa dibaca launcher disebutkan di stderr,
dan perubahan di dalamnya tidak memicu build; folder lain tetap
memicunya.

`mcp:install` langsung mengompilasinya sekali dan keluar dengan kode 1 bila
build itu gagal (`--no-build` menyerahkan build ke start pertama). Build
baru dihitung setelah lengkap; build yang gagal dihapus, dan launcher
melayani dari build lengkap terakhir, atau dengan `dart run` bila belum ada
(yang dicetak `dart run` sebelum server menjawab lalu masuk ke stderr).
Entri yang masih berupa default `dart run` lama diganti, dan `--force` juga
menulis ulang launcher yang sudah diubah dan mengganti entri `daravel`
apa pun.

Claude Code membaca `.mcp.json` dari proyek; untuk mendaftarkan server
secara manual:

```bash
claude mcp add daravel -- dart tool/dartisan_mcp.dart
```

Launcher paling berguna di Windows, karena di sana `dart run` bisa memakan
beberapa menit. Setiap build masuk ke folder baru. Launcher dan server yang
dijalankannya sama-sama memegang lock pada build itu: setelah server mulai
melayani, build itu tetap ada selama server berjalan, juga bila launcher
dimatikan. Launcher yang dimatikan saat server-nya masih start bisa
kehilangan build itu oleh pembersihan dari build lain yang selesai saat
itu. Build berikutnya yang berhasil menghapus build lama yang tidak dipegang
server yang sedang berjalan, dan membiarkan yang lain untuk build
sesudahnya. Ctrl+C
menghentikan server (di Windows dengan mengakhirinya); client yang
mengakhiri launcher dengan cara lain mengakhiri server saat client itu
menutup input server.

Entri `.mcp.json`, yang juga dibaca client MCP lain:

```json
{
  "mcpServers": {
    "daravel": {
      "command": "dart",
      "args": ["tool/dartisan_mcp.dart"]
    }
  }
}
```

`doctor` memberi peringatan bila entri ini dijalankan dengan shell milik
satu sistem operasi (`powershell`, `pwsh`, `cmd`, `bash`, `sh`, `zsh`,
`fish`), yang mungkin tidak ada di mesin lain, dengan `dart run`, atau
dengan script Dart yang tidak dimiliki proyek. `dartisan mcp:install
--force` menulis entri di atas. `doctor --production` melewatinya: ini
tooling mesin yang mengerjakan proyek, bukan tooling server.

### DDEV
<!-- sha256:c53bdb3f6d02 -->

Di proyek [DDEV](https://ddev.com) (yang punya `.ddev/config.yaml`), paket
di-resolve di dalam web container, jadi `dart` di host tidak bisa
menjalankan CLI proyek. `mcp:install` mengenali ini dan mendaftarkan server
di dalam container:

```json
{
  "mcpServers": {
    "daravel": {
      "command": "ddev",
      "args": ["dartisan", "mcp:serve"]
    }
  }
}
```

Command ini juga menambahkan custom command `.ddev/commands/web/dartisan`
bila belum ada, sehingga `ddev dartisan migrate` dan command lain juga
berjalan di container. Entri yang masih berisi default host (launcher
`dart tool/dartisan_mcp.dart`, atau `dart run ...` yang lama) diganti,
karena tidak bisa berjalan di sana. Entri yang sudah Anda ubah
dipertahankan. Setelah menambahkan DDEV ke proyek yang sudah ada, jalankan
lagi `ddev dartisan mcp:install`. `dartisan new --mcp` berjalan sebelum DDEV
dikonfigurasi, jadi yang ditulis adalah entri untuk host.

## Tampilan dan sponsor
<!-- sha256:fa1f767a8a0f -->

Di terminal, `dartisan` tanpa command menampilkan word-mark singkat beserta
versi Daravel, Dart, dan OS, lalu command yang dikelompokkan menurut bagian
namanya sebelum `:`, seperti `php artisan list`, dengan command Anda sendiri
di bagian akhir pada kelompok `project`:

```text
 _| _. ._|_ o _  _. ._
(_|(_|| |_ |_> (_|| |   Daravel <version> · Dart <sdk> · <os>
                        Made with the help of our sponsors ♥ github.com/sponsors/daravel-dev
```

Saat di-pipe atau di CI, command yang sama mencetak teks usage polos, sehingga
skrip melihat keluaran yang sama seperti sebelumnya. `dartisan list`
menampilkan kelompoknya; `list --raw` memberi nama saja, satu per baris (untuk
shell completion), dan `list --format=json` memberi `[{name, description,
group}]`.

Warna dipakai di terminal yang mendukung escape ANSI. `--no-color`,
`NO_COLOR`, `DARTISAN_NO_COLOR=1`, atau `TERM=dumb` mematikannya; `--ansi`
memaksanya, untuk pager seperti `less -R`. Flag ini boleh diletakkan di mana
saja sebelum `--`. Keluaran command lain tidak berubah karenanya.

`dartisan about` diakhiri bagian **Daravel** (versi, Dart SDK, OS, arsitektur,
AOT atau JIT, `APP_ENV`), yang berguna ditempel di laporan bug, dan bagian
**Community** berisi dokumentasi, issue tracker, dan halaman sponsor;
`about --json` mencetak semuanya.

Daravel berjalan berkat para sponsornya. `dartisan sponsor` menunjukkan cara
membantu (`--open` membuka halamannya). Setelah `build`, `upgrade`,
`self-update`, `test`, atau `migrate` pertama di sebuah proyek berhasil, satu
baris redup berterima kasih kepada mereka, diikuti cara menyembunyikannya.
Baris itu tidak pernah muncul setelah kegagalan, di CI, di luar terminal, atau
lebih dari sekali sehari, dan CLI tidak melakukan panggilan jaringan untuknya.
Matikan selamanya dengan `dartisan sponsor --hide` (disimpan di
`~/.dartisan/config.json`; `--show` mengembalikannya, `--status`
memberitahukan statusnya) atau dengan `DARTISAN_NO_NUDGE=1`.

## Command buatan sendiri
<!-- sha256:93e65cc44a30 -->

```dart
final class SendReports extends DaravelCommand {
  SendReports(super.createApp);

  @override
  String get name => 'reports:send';

  @override
  String get description => 'Email the weekly reports.';

  @override
  Future<int> run() => withApp((app) async {
    // Aplikasi sudah di-boot; facade bisa dipakai di sini.
    return 0;
  });
}
```

`dartisan make:command SendReports` menulis ini dan mendaftarkannya di
`bootstrap/commands.dart`.

Sebuah command bertanya dengan `ask`, `secret`, `confirm`, dan `choice`
(padanan `$this->ask()` dan kawan-kawannya di Laravel, sejak 1.30):
pertanyaannya ditulis ke stdout dan jawabannya adalah satu baris dari
stdin.

```dart
final name = ask('What is the name?', defaultValue: 'Ana');
final password = secret('Password?'); // tidak di-echo di terminal
final role = choice('Which role?', ['admin', 'editor'], defaultValue: 'editor');
if (!confirm('Create $name as $role?')) {
  return 1;
}
```

Jawaban kosong, atau akhir input (stdin tertutup, seperti di CI atau
pipe), berarti nilai default: `''` untuk `ask` dan `secret` tanpa default,
`false` untuk `confirm` kecuali `defaultValue: true`. `confirm` menerima
`y`, `yes`, `n`, dan `no` dengan huruf besar atau kecil, dan bertanya lagi
untuk jawaban lain; `choice` menerima sebuah opsi atau nomornya dan
bertanya lagi untuk jawaban lain (pertanyaan beserta opsinya juga,
seperti di Laravel), dan tanpa default, akhir input adalah
error. `Command<int>` biasa mendapatkannya dengan `with ConsolePrompts`.
Test menjawabnya dengan `expectsQuestion` dan kawan-kawannya
([Testing](testing.md#command-dartisan)).

### Berhenti dengan rapi
<!-- sha256:370e2abe614a -->

Command yang menjalankan pekerjaan di latar belakang (sinkronisasi
berkala, worker paralel, request yang masih berjalan setelah kode yang
memulainya selesai) mendaftarkannya ke `app.shutdownScope`. Dengan begitu
pekerjaan itu selesai sebelum aplikasi menutup koneksi Redis, database, dan
broadcasting-nya. Dengan `trapStopSignals: true`, `SIGTERM` (dikirim
systemd, Docker, dan Kubernetes) dan `SIGINT` (Ctrl+C) menghentikan scope
alih-alih mengakhiri proses, seperti `$this->trap()` di Laravel:

```dart
@override
Future<int> run() => withApp((app) async {
  final scope = app.shutdownScope;
  scope.periodic(const Duration(seconds: 5), syncPrices);
  scope.track(warmCache().timeout(const Duration(seconds: 10)));
  await scope.stopped; // SIGTERM atau SIGINT
  return 0;
}, trapStopSignals: true);
```

- `track(future)` membiarkan future itu selesai lebih dulu. Error-nya
  di-log dan tidak diteruskan.
- `periodic(period, task)` menjalankan `task` setiap `period`, satu per
  satu, sampai scope berhenti. Yang sedang berjalan saat itu dibiarkan
  selesai.
- `stopping` dan `stopped` memberi tahu loop agar tidak memulai pekerjaan
  baru. `stop()` menghentikan scope dari kode command sendiri.
- `cancellation` adalah `CancellationToken` yang dibatalkan saat pekerjaan
  ditinggalkan (lihat di bawah). Pekerjaan yang dimulai dengan
  `scope.cancellation.run(...)` lalu berakhir sendiri: query berikutnya gagal,
  dan transaksinya di-rollback.

Saat command selesai, atau begitu sinyal berhenti datang, command dan
pekerjaan yang didaftarkannya punya waktu `SHUTDOWN_TIMEOUT` (default 30s)
untuk selesai. Setelah itu aplikasi di-shutdown. Pekerjaan yang masih
berjalan saat itu ditinggalkan dan di-log sebagai warning, bersama error
command itu sendiri bila ia melempar error, dan command keluar dengan kode
1. Rilis berikutnya mungkin memberi drain yang dipaksa kode tersendiri, sama
dengan milik server. Command dengan `trapStopSignals` lalu mengakhiri
prosesnya, karena pekerjaan yang ditinggalkan bisa memegang timer atau
socket yang membuat proses tetap hidup. Hal ini tidak terjadi bila
scheduler menjalankannya di dalam prosesnya sendiri (`schedule.command`,
`DartisanRunner.runNamed`), atau bila command berjalan di isolate yang
dijalankan program Anda: di sana command mengembalikan 1. Sinyal kedua
langsung meninggalkan pekerjaan itu. Atur `SHUTDOWN_TIMEOUT` di bawah stop
timeout service manager Anda: Docker menunggu 10s secara default,
Kubernetes 30s, dan systemd 90s.

Command yang tidak mendaftarkan apa pun dan tidak menangkap sinyal berjalan
seperti sebelumnya: ia tidak membaca `SHUTDOWN_TIMEOUT`, dan sinyal langsung
mengakhiri proses.
