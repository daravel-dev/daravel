<!-- source: laravel-coexistence.md -->
<!-- sha256:e96a28d61abe -->
# Koeksistensi dengan Laravel

Tujuan produk Daravel adalah aplikasi Laravel dan aplikasi Daravel bisa
berjalan berdampingan di database yang sama, dan sebuah codebase bisa
berpindah ke arah mana pun. Itu bisa terjadi karena format yang dibaca dan
ditulis kedua sisi adalah format Laravel, dan **suite konformansi**
menguncinya:

- `packages/daravel/test/conformance/` menjalankan setiap kontrak di bawah ini
  terhadap framework (`dart test --tags conformance`);
- fixture-nya mengutip sumber Laravel 13 / Sanctum 4 asalnya (Laravel 10
  sampai 12 menulis format yang sama)
  (`packages/daravel_test/lib/src/conformance/`), dan pesan validasi
  dibangkitkan dari `lang/en/validation.php` dari Laravel
  (`dart run tool/conformance/sync_laravel_messages.dart`);
- aplikasi mendapat matcher yang sama dari
  `package:daravel_test/conformance.dart`.

## Pengaturan untuk database bersama
<!-- sha256:a4731936c68c -->

```dotenv
APP_KEY=base64:...        # kunci yang sama dengan aplikasi Laravel
```

Hanya itu: default Daravel sama dengan Laravel, yaitu
`APP_CIPHER=AES-256-CBC` dan `HASH_DRIVER=bcrypt` (lihat
[Hashing](auth.md#hashing) dan [Enkripsi](auth.md#enkripsi)). Jika aplikasi Laravel
mengubahnya, samakan nilainya.

### Versi Laravel yang lebih lama
<!-- sha256:44e89157271f -->

Laravel 10, 11, 12 dan 13 mengirim pesan validasi, ringkasan 422, dan pesan
404/405 yang sama, sehingga tidak perlu pengaturan tambahan. Untuk aplikasi
di Laravel yang lebih lama, yang client-nya mungkin menampilkan atau
membandingkan string ini, set versi mayornya:

```dotenv
COMPAT_LARAVEL_VERSION=8
```

| `COMPAT_LARAVEL_VERSION` | Pesan validasi | `message` 422 | Route tidak dikenal (404) | Method salah (405) |
| :-- | :-- | :-- | :-- | :-- |
| `10` sampai `13` (default `12`) | `The email field must be a valid email address.` | error pertama + `(and N more errors)` | `The route api/x could not be found.` | `... not supported for route api/x. ...` |
| `9` | `The email must be a valid email address.` | sama dengan 10 | sama dengan 10 | sama dengan 10 |
| `8` | sama dengan 9 | `The given data was invalid.` | kosong | `... not supported for this route. ...` |

Pesan yang di-set aplikasi sendiri (`messages:` atau translation) dipakai
apa adanya. `Response.json(data, phpCompatible: true)` menulis byte yang
sama dengan `json_encode()` PHP (`\/`, escape `\u`, `[]` untuk map kosong),
untuk client yang membandingkan atau menandatangani body respons.

Paginator juga mengikuti versi itu: `page` di setiap link `paginate()` dan
`current_page_url` dari `simplePaginate()` ditulis mulai 12, `next_cursor`
dan `prev_cursor` dari `cursorPaginate()` mulai 9
([Paginasi](database.md#paginasi)).

JSON model tidak memerlukan switch versi: Laravel 8 sampai 13 menyerialkan
model dengan cara yang sama, dan `Model.toJson` mengikutinya. Entri
`appends:` yang menamai atribut yang sudah ada menggantikannya di tempat
(posisi key sama), dan cast `datetime:FORMAT`, di Daravel
`Cast.dateTimeFormat('Y-m-d H:i:s')`, ditulis dalam format `date()` PHP
tersebut dalam UTC, seperti Laravel menulis `created_at` yang diformat
(timestamp diserialkan ke UTC sebelum diformat). Tanggal tanpa format tetap
ISO-8601 UTC (`Carbon::toJSON()`).

## Apa yang dibagi, dan bagaimana
<!-- sha256:ee5798c56467 -->

| Area | Kontrak |
| :-- | :-- |
| Tabel `migrations` | `id`, `migration`, `batch`; migrasi framework memakai nama dari Laravel (`0001_01_01_000001_create_cache_table`, ...) |
| `users` | kolom skeleton Laravel 13 |
| `cache`, `cache_locks` | skema Laravel 13, termasuk index `expiration`. Nilainya tidak dibagi: lihat di bawah |
| `jobs`, `job_batches`, `failed_jobs` | skema Laravel 13 |
| `personal_access_tokens` | skema Sanctum 4; token `{id}\|{40 karakter}{crc32b}`, yang disimpan SHA-256-nya; `tokenable_type` = `App\Models\User` |
| `notifications` | skema Laravel 13; `type` `App\Notifications\...`, `notifiable_type` adalah alias morph atau `morphClass` model, `data` JSON ([Mail](mail.md)) |
| `features` | skema dan serialisasi scope Pennant ([Feature flag](feature-flags.md)) |
| Broadcasting | protokol Pusher dari Laravel Reverb: Echo terhubung ke Daravel, `/broadcasting/auth` menandatangani seperti Laravel, Laravel mem-broadcast lewat Daravel dan Daravel lewat Reverb, notifikasi di `private-App.Models.User.{id}` ([Broadcasting](broadcasting.md)) |
| Password | bcrypt `$2y$` dua arah (hash argon2id butuh dukungan argon2 di PHP) |
| String `Crypt` | `base64(json{iv, value, mac, tag})`, AES-256-CBC + HMAC atau AES-256-GCM |
| Error JSON | body dan pesan 401/403/404/405/413/422/429/500, lihat [Respons](responses.md) |
| Paginasi | body `paginate`, `simplePaginate`, `cursorPaginate`, jendela link, encoding cursor |
| Resource | `{data}`, `{data, links, meta}` |
| Tanggal | `2026-01-02T03:04:05.000000Z` |
| Route | nama, URI, dan parameter `apiResource` |
| Signed URL | yang relatif (`absolute: false`, `signed:relative`): HMAC-SHA256 dari path dan query dengan kunci `APP_KEY` apa adanya; `APP_PREVIOUS_KEYS` ikut memverifikasi ([Routing](routing.md#signed-url)) |

**Menambahkan Laravel ke proyek Daravel.** `dartisan new` membuat `users` dalam
migrasi yang namanya sama dengan milik Laravel, jadi `php artisan migrate`
menganggap migrasinya sendiri sudah dijalankan, dan `password_reset_tokens`
serta `sessions`, yang juga dibuat migrasi itu, tidak ada. Beri aplikasi Laravel
sebuah migrasi yang membuat keduanya, dengan panggilan `Schema::create` dari
`0001_01_01_000000_create_users_table` miliknya, sebelum ia me-reset password
atau menyimpan session di database (default-nya). Biarkan migrasi itu bertanya
ke `Schema::hasTable` dulu untuk masing-masing tabel, dan biarkan `down()`-nya
tidak menghapus apa pun: di database kosong migrasi Laravel sendiri sudah
membuat keduanya, dan `sessions` bisa jadi buatan `CreateSessionsTable`.

**Tabel yang sudah dibuat Laravel.** `dartisan migrate` memakai tabel yang sudah
ada, seperti `personal_access_tokens` dan `features`, apa pun nama migrasi yang
membuatnya (`php artisan install:api` memberinya tanggal hari itu). Tabel dari
rilis yang lebih lama bisa jadi tidak punya kolom yang dipakai di sini. Setiap
`migrate` menyebutnya di stderr, lengkap dengan `ALTER TABLE` yang
menambahkannya, sampai kolom itu ada:

| Tabel | Tanpa | Selama itu |
|---|---|---|
| `personal_access_tokens` dari Sanctum 2 | `expires_at` | `Auth.issueToken` gagal |
| `failed_jobs` dari Laravel 7 dan yang lebih lama | `uuid` | job yang gagal tidak bisa dicatat |
| `activity_log` dari Spatie 3.x | `event`, `batch_uuid` | tidak ada yang bisa dicatat |
| `activity_log` dari Spatie 5.x | `batch_uuid` | tidak ada yang bisa dicatat |
| `media` dari Spatie 8.x dan yang lebih lama | `generated_conversions`; sampai 7.x juga `uuid`, `conversions_disk` | file tidak bisa ditambahkan |

Kolomnya ditambahkan dalam keadaan kosong. Isinya untuk baris yang sudah ada,
menurut paket Laravel-nya, dijelaskan di panduan upgrade paket itu.

**Rollback.** `dartisan migrate:rollback` dan `migrate:reset` melewati migrasi
milik Laravel, seperti `php artisan` melewati milik Daravel, dan migrasi itu
tetap tercatat. Bila sebuah tabel hilang padahal salah satunya menambahkan kolom
ke sana, kolom itu tidak kembali bersama tabelnya: `php artisan migrate`
menganggap migrasinya sudah dijalankan. Jadi rollback dulu migrasi Laravel.

Migrasi yang dikenal keduanya dengan nama yang sama adalah satu migrasi untuk
keduanya, dan rollback di sini juga menghapus tabel-tabelnya. **`users`
terhapus bersama semua barisnya**; token, `features`, tabel cache, queue, dan
tabel lain yang [mungkin milik Laravel](database.md#migrasi) tetap ada selama
berisi baris. Token, session, dan fitur mengenali penggunanya dari id, dan
`users` yang baru mulai lagi dari 1: kosongkan juga tabel-tabel itu, atau
isinya berlaku untuk siapa pun yang mendapat id tersebut. Namanya lalu tidak
tercatat lagi, dan `php artisan migrate` akan berhenti di tabel itu: jalankan
dulu `dartisan migrate`, yang memakai tabel itu apa adanya dan mencatat lagi
namanya.

## Perbedaan yang disengaja
<!-- sha256:4530ace2be11 -->

| Laravel | Daravel | Alasannya |
| :-- | :-- | :-- |
| `HASH_VERIFY` menolak driver lain | menerima bcrypt dan argon2id saat driver diganti | Agar `rehashPasswordIfRequired` bisa meng-upgrade hash lama (lihat [Hashing](auth.md#hashing)) |
| JSON meng-escape `/` dan non-ASCII (`\/`, `é`) | UTF-8 apa adanya | Setara setelah di-decode; cursor memakai escaping PHP |
| Setiap route `api/*` menjawab origin lain (`Access-Control-Allow-Origin: *`) | tidak ada, sampai `CorsMiddleware` menyebutnya | Client browser di origin lain memerlukannya sebelum endpoint-nya pindah ([Keamanan](security.md)) |
| Setiap respons berisi `Cache-Control: no-cache, private` kecuali diatur sendiri | hanya yang diatur handler atau `cache.headers` | Proxy atau browser di depannya bisa menyimpan yang sebelumnya tidak disimpan |
| Body JSON yang tidak bisa diurai dianggap tanpa input (lalu 422, atau tidak apa-apa) | `400` | Client tahu apa yang salah |
| Redirect ke path aplikasi bersifat absolut (`http://shop.test/me`) | seperti yang ditulis (`/me`) | Client menafsirkan keduanya sebagai URL yang sama |
| `$model->with(...)` | `with_(...)` | `with` adalah kata kunci Dart |
| Rule URL menerima panjang berapa pun | menolak > 8 192 karakter | Waktu validasi yang terbatas (suite keamanan) |
| `QueryException` menulis binding ke pesannya | mempertahankan placeholder `?` | Nilai (hash password, email) tidak masuk log; nilainya ada di `bindings` |
| Job unik dengan `uniqueFor` 0 dikunci selamanya | dikunci 365 hari | Lock yang tertinggal karena crash akhirnya kedaluwarsa |
| Savepoint yang di-release lalu di-rollback bersama induknya mempertahankan lock job unik yang di-dispatch-nya sampai `uniqueFor` | mengembalikan lock-nya | Rollback membatalkan dispatch-nya |

Validasi juga berbeda dari Laravel: `ValidationException` adalah
`HttpException`, `boolean` biasa menerima lebih banyak (deviasi yang
sudah diketahui), nilai request di
dalam pesan dipotong pada 255 karakter, dan placeholder hanya dibaca dari
template (lihat [Validasi](validation.md#perbedaan-daravel-dari-laravel)).

## Di mana Dart sengaja berbeda dari PHP
<!-- sha256:86bf992359a5 -->

Beberapa idiom Laravel tidak mungkin ada di bahasa yang dikompilasi AOT dan
bertipe statis. Daravel mempertahankan tujuannya dan mengubah mekanismenya:

| Laravel (PHP) | Mengapa tidak bisa dibawa | Daravel |
| :-- | :-- | :-- |
| I/O sinkron: `User::find(1)` | Dart menjalankan I/O di event loop | `await User.query().find(1)` |
| Property dan method ajaib (`__get`, `__call`) | Tidak ada reflection di biner AOT (`dart:mirrors` tidak tersedia) | Accessor bertipe yang ditulis `dartisan make:model` / `model:sync` |
| Autoloading dan pemindaian folder | Compiler AOT membuang kode yang tidak pernah di-import `main()` | Registry eksplisit di `bootstrap/`, dirawat oleh `make:*` dan dicek `dartisan lint` |
| Parameter controller yang diinjeksi (`store(StoreRequest $r, User $u)`) | Signature tidak bisa diintrospeksi saat runtime | Handler menerima `Request`; `FormRequest.run`, `request.param<T>()`, dan route model binding |
| Satu tipe `array` dan perbandingan longgar | Sound null safety; `List` dan `Map` adalah tipe yang berbeda | `ValidatedData`, map, dan list yang bertipe |
| `eval` dan closure di queue | Tidak ada compiler di dalam biner; closure tidak bisa menyeberang proses | Job adalah kelas `Job` yang didaftarkan di `bootstrap/jobs.dart` |
| UI reflektif yang dikendalikan server (Livewire, Filament, Nova) | Bergantung pada hydration property secara reflektif | Flutter (web, mobile, desktop) atau SPA di atas API JSON |

## Yang belum dibagi
<!-- sha256:343a2889f0b4 -->

**Nilai cache.** Kedua framework bisa memakai satu tabel `cache`, tetapi Laravel
menyimpan teks `serialize()` dan Daravel menyimpan JSON. Nilai tulisan pihak lain
dibaca sebagai cache miss di sini (di bawah key denylist JWT atau `.idempotent()`,
yang hanya ditulis Daravel, request-nya ditolak; entri maintenance mode
[dibaca](deployment.md#beberapa-server)), tetapi Laravel menjawab nilai tulisan
Daravel dengan error (`unserialize(): Error at offset 0`), dan dengan key yang
sama keduanya akan saling menimpa. Lock job di queue (job unik, `WithoutOverlapping`, debounce)
juga entri cache, dengan nama key Laravel (`laravel_unique_job:<job>:<id>` sesudah
awalan), dan kedua aplikasi hanya melihat lock satu sama lain bila
`CACHE_PREFIX`-nya sama. Jadi untuk saat ini awalan adalah pilihan. Awalan berbeda
memisahkan nilai, tetapi job unik yang sama lalu bisa tertunda di kedua aplikasi
sekaligus. Awalan yang sama membagi lock, dan kedua aplikasi lalu saling menimpa
nilai pada key yang sama.

Key lock sesudah awalan adalah milik Laravel:
`laravel_unique_job:<displayName>:<uniqueId>` untuk job unik,
`laravel-queue-overlap:<displayName>:<key>` untuk `WithoutOverlapping`
(`laravel-queue-overlap:<key>` bila di-share), dan
`laravel_debounced_job:<displayName>:<debounceId>` untuk job yang
di-debounce. `<displayName>` adalah `displayName` job, sehingga kedua
aplikasi berbagi lock bila nilainya adalah nama class job Laravel. Laravel
menamai lock unik class job yang mendefinisikan `displayName()` dengan hash
XXH3-128 dari nama itu; set `Job.uniqueKeyHashesDisplayName` pada job
Daravel agar melakukan hal yang sama. Kode yang membaca key ini sendiri
menyusunnya dengan `QueueLockKeys`. Sejak 1.31 lock unik dan
overlap hanya memakai nama-nama ini; job yang di-debounce masih ditulis juga
dengan nama lamanya, untuk worker 1.28 sampai 1.30 selama deploy. Rilis sebelum 1.28 memakai nama sendiri, dan 1.28 sampai 1.30
mengambil keduanya. Jadi rolling deploy dari 1.27 atau yang lebih lama
melewati salah satu rilis itu dulu, lalu semua job yang masuk queue dari 1.27
atau yang lebih lama diselesaikan, termasuk yang ditunda, sebelum naik ke
1.31; atau queue dikosongkan sebelum deploy. Bila tidak, instance lama dan
baru tidak melihat lock satu sama lain: job unik bisa masuk queue dua kali,
dan job yang di-debounce bisa berjalan dua kali atau tidak sama sekali. Dari
1.28 sampai 1.30, upgrade dulu yang men-dispatch job, baru worker-nya. Worker
1.30 atau yang lebih lama menjalankan setiap dispatch dari satu burst
debounced yang dibuat rilis setelahnya, bukan hanya yang terbaru, sampai
worker itu ikut di-upgrade, dan burst yang di-dispatch oleh keduanya bisa
berjalan satu kali untuk masing-masing; dalam kasus yang jarang, pada
penyimpanan lock selain `database`, hanya yang lebih lama dari dua dispatch
yang dibuat bersamaan yang berjalan.

**Rate limit.** Middleware `throttle` dan `RateLimiter` tiap aplikasi menghitung
sendiri-sendiri, juga di satu cache store: batas 5 login per menit menjadi 5 di
masing-masing selama keduanya melayani endpoint itu. Biarkan satu aplikasi saja
yang melayaninya, atau hitung dengan [`Redis.throttle`](redis.md), yang dibagi
keduanya.

**Queue.** Kedua framework bisa memakai satu tabel `jobs`, tetapi
masing-masing hanya menjalankan job miliknya sendiri: payload Laravel
membawa command yang di-serialize PHP, sedangkan payload Daravel membawa job
Dart yang terdaftar. Worker Daravel mengenali job Laravel dan melewatinya
tanpa menyentuhnya (tidak di-reserve, `attempts` tidak berubah, dicatat
sekali di log), sehingga worker Laravel tetap memprosesnya. Worker Laravel
tidak bisa melakukan hal yang sama untuk job Daravel, jadi beri Daravel nama
queue sendiri, misalnya `Queue.dispatch(job).onQueue('daravel')` dengan
`dartisan queue:work --queue=daravel`, dan biarkan `queue:work` Laravel di
queue miliknya.
Keduanya juga bisa memakai satu tabel `failed_jobs`: `queue:retry` di sisi mana
pun mengembalikan job milik sisi lain ke queue-nya. Daravel mempertahankan payload
yang ditulis Laravel, kecuali jumlah percobaan dan jendela retry, yang dimulai lagi
seperti pada `queue:retry` milik Laravel; panjang jendelanya ditambahkan sebagai
`daravel:retryWindow`. Jendela itu hanya dimulai lagi untuk job Laravel 12 atau
lebih baru: panjangnya dihitung dari `createdAt`, yang tidak ada di payload
versi sebelumnya, dan menjadi terlalu panjang untuk job yang sudah pernah diulang
oleh Laravel sendiri. Laravel menulis ulang payload job Daravel dari array PHP,
sehingga objek kosong di data job (`{"options": {}}`) menjadi list kosong; jadi
buat `fromJson` menerima keduanya. Daravel hanya mengembalikan job yang
koneksinya adalah tabel `jobs` di sini; job Laravel di Redis atau SQS diulang
dengan `php artisan queue:retry`.

[Tabel paritas](../parity.md) mencantumkan setiap API yang dipetakan dan apa
yang belum ada.

**Event model.** Observer atau listener berjalan di aplikasi yang menulis. Yang
dilakukan satu aplikasi saat `created` atau `deleted` tidak terjadi untuk baris
yang ditulis aplikasi lain.

Untuk memindahkan aplikasi endpoint demi endpoint, lihat
[Migrasi dari Laravel](migrating-from-laravel.md).
