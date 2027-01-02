<!-- source: migrating-from-laravel.md -->
<!-- sha256:82eb4a201c5d -->
# Migrasi dari Laravel, route demi route

Anda tidak harus menulis ulang aplikasi Laravel sekaligus. Karena Daravel
membaca dan menulis format Laravel (lihat [Koeksistensi dengan
Laravel](laravel-coexistence.md)), kedua aplikasi bisa melayani satu API
dari satu database sementara endpoint dipindahkan satu per satu. Inilah pola
*Strangler Fig*: reverse proxy mengirim endpoint yang sudah dipindahkan ke
Daravel dan sisanya ke Laravel, dan bagian Daravel terus tumbuh sampai
Laravel bisa dimatikan. Pola ini juga berlaku ke arah sebaliknya.

```
                 ┌──────────────── reverse proxy (Caddy / nginx) ───────────────┐
 client  ──TLS──▶│  /api/orders*, /api/reports*  ──▶ Daravel  (127.0.0.1:8000)  │
                 │  semua yang lain              ──▶ Laravel  (php-fpm)         │
                 └──────────────────────────────────────────────────────────────┘
                                 keduanya ──▶ satu database PostgreSQL
```

## Sebelum memulai
<!-- sha256:fa665ca57b46 -->

- **Server database yang sama.** Daravel berjalan di MySQL, MariaDB,
  PostgreSQL, dan SQLite, jadi bisa memakai database aplikasi Laravel apa
  adanya.
- **API dengan bearer token.** Personal access token Sanctum bekerja di
  kedua sisi. Cookie session dan CSRF dibagi lewat [daravel_session](sessions.md)
  (`APP_KEY` dan penyimpanan yang sama); mode SPA stateful dari Sanctum
  belum, jadi route yang bergantung padanya tetap di Laravel.
- Format **Laravel 12** langsung tersedia; [suite konformansi](laravel-coexistence.md)
  mengunci Laravel 13 dan Sanctum 4. Untuk versi lain dari 8 sampai 13, set
  `COMPAT_LARAVEL_VERSION`, seperti yang dilakukan `dartisan adopt`: paginator
  berbeda sebelum 12, session sejak 13, dan lebih banyak lagi di 8 dan 9
  (lihat akhir halaman ini).

## 1. Bagikan secret dan database
<!-- sha256:30987bf4d873 -->

`dartisan adopt` mengerjakan langkah ini untuk Anda. Command ini membaca proyek
Laravel (dan tidak pernah mengubahnya), menyalin `APP_KEY`, cipher,
pengaturan `DB_*`, dan parameter hashing ke `.env` proyek ini, menetapkan
`CACHE_PREFIX` yang terpisah, lalu mengecek versi Laravel, driver database,
dan tabel-tabel bersama. Cara Laravel terhubung ke database ikut diambil:
CA, `sslmode`, dan `DB_URL`, juga dari `config/database.php`. PHP tidak
dijalankan: yang dibaca di sana hanya nilai biasa, `env('KEY')`, dan
`env('KEY', 'default')`. Apa yang tidak bisa diambil disebutkan, beserta
pengaturan yang perlu Anda isi; jika hal itu menentukan apakah server
diperiksa, yang ditulis adalah `DB_SSLMODE=verify-full`, kecuali proyek ini
sudah menetapkan mode sendiri:

```bash
dart run bin/dartisan.dart adopt ../shop --check   # hanya laporan
dart run bin/dartisan.dart adopt ../shop           # menulis .env (backup: .env.before-adopt)
```

Bila dilakukan manual, pengaturannya:

```dotenv
# .env Daravel: database yang sama dan kunci yang sama dengan Laravel
APP_KEY=base64:...            # disalin dari .env Laravel
DB_CONNECTION=pgsql
DB_HOST=127.0.0.1
DB_DATABASE=shop
DB_USERNAME=shop
DB_PASSWORD=...
AUTH_TOKEN_EXPIRATION=        # menit; samakan dengan config('sanctum.expiration')
CACHE_PREFIX=daravel_cache_   # pisahkan key cache (nilainya tidak portabel)
```

Cipher (`AES-256-CBC`) dan hasher password (bcrypt) sudah sama dengan
default Laravel. Set `APP_CIPHER` atau `HASH_DRIVER` hanya bila aplikasi
Laravel mengubahnya. `tokenable_type` milik token tetap `App\Models\User`,
jadi token yang diterbitkan Laravel bisa dipakai login di Daravel, begitu
juga sebaliknya.

## 2. Tentukan satu pemilik skema
<!-- sha256:41622c27bf08 -->

Kedua framework mencatat migrasi di tabel `migrations` yang sama. Biarkan
satu sisi memiliki skema selama keduanya berjalan:

- **Laravel pemiliknya** (pilihan yang biasa di awal): tabel dan kolom baru
  ditulis sebagai migrasi Laravel, dan `dartisan migrate` tidak dijalankan
  terhadap database bersama. `bootstrap/migrations.dart` milik Daravel tetap
  membangun skema untuk test dan database lokalnya sendiri, jadi cerminkan
  tabel-tabel Laravel di sana. Nama migrasi hanya cocok di tempat Daravel
  memakai nama dari Laravel (`0001_01_01_000001_create_cache_table`,
  `..._create_jobs_table`; di Laravel 10 dan sebelumnya namanya lain, tetapi
  migrasi ini membiarkan tabel yang sudah ada); yang lain, seperti migrasi
  `users` atau migrasi
  Sanctum yang dipublikasikan `php artisan install:api` dengan timestamp
  baru, akan dianggap belum dijalankan dan gagal karena tabelnya sudah ada.
  Jangan pernah menjalankan `dartisan migrate:fresh` atau `migrate:reset` di
  sana: keduanya juga menghapus atau me-rollback tabel Laravel.
- **Daravel pemiliknya** (setelah sebagian besar kode pindah): pindahkan
  migrasi yang tersisa ke `bootstrap/migrations.dart` dengan nama yang sama
  dan berhenti menjalankan `php artisan migrate`.

## 3. Pindahkan satu endpoint
<!-- sha256:2a9bbc53b958 -->

Mulailah dengan endpoint yang hanya membaca. Pertahankan URI, nama route,
dan bentuk responsnya:

```php
// Laravel: routes/api.php
Route::get('/orders/{order}', [OrderController::class, 'show'])
    ->middleware('auth:sanctum')->name('orders.show');
```

```dart
// Daravel: routes/api.dart
router
    .get('/orders/{order}', orders.show)
    .name('orders.show')
    .middleware([Mw.auth()])
    .returns(OrderResource.schema, name: 'Order');
```

Body error (401, 403, 404, 422, 429), paginasi, dan JSON resource sama
dengan Laravel, jadi client tidak bisa membedakan sisi mana yang menjawab.
Untuk mengeceknya, bandingkan kedua dokumen OpenAPI
(`dartisan openapi:generate` dengan output Scribe atau Scramble) dan
jalankan request yang sama terhadap keduanya:

```bash
for host in laravel.internal daravel.internal; do
  curl -s -H "Authorization: Bearer $TOKEN" "http://$host/api/orders/42" | jq -S . > "$host.json"
done
diff laravel.internal.json daravel.internal.json
```

Di test Daravel, matcher dari `package:daravel_test/conformance.dart`
memeriksa bentuk Laravel secara langsung.

Bila sebuah jawaban masih bisa berbeda, referensinya menyebutkannya: untuk
[rule](validation.md#perbedaan-daravel-dari-laravel), untuk
[model](orm.md#perbedaan-dari-laravel), dan untuk
[kolom JSON](database.md#kolom-json). Lihat ke sana lebih dulu untuk endpoint
yang mengembalikan baris tanpa model, memakai `exclude_if` sebelum rule yang
menyebut field yang sama, atau memberi eager load batasan dengan `orWhere`.

## 4. Arahkan di proxy
<!-- sha256:641abe056437 -->

### Caddy
<!-- sha256:d4d08f30e4a7 -->

```caddyfile
api.example.com {
	# Endpoint yang sudah dilayani Daravel
	@daravel path /api/orders /api/orders/* /api/reports/*
	handle @daravel {
		reverse_proxy 127.0.0.1:8000
	}

	# Sisanya tetap di Laravel
	handle {
		root * /var/www/shop/public
		php_fastcgi unix//run/php/php8.3-fpm.sock
		file_server
	}
}
```

### nginx
<!-- sha256:4330a5294a73 -->

```nginx
upstream daravel { server 127.0.0.1:8000; keepalive 32; }

server {
    listen 443 ssl http2;
    server_name api.example.com;
    root /var/www/shop/public;

    # Endpoint yang sudah dilayani Daravel
    location ~ ^/api/(orders|reports)(/|$) {
        proxy_pass http://daravel;
        proxy_http_version 1.1;
        proxy_set_header Connection "";
        proxy_set_header Host $host;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
    }

    # Sisanya tetap di Laravel
    location / {
        try_files $uri $uri/ /index.php?$query_string;
    }
    location ~ \.php$ {
        include fastcgi_params;
        fastcgi_param SCRIPT_FILENAME $realpath_root$fastcgi_script_name;
        fastcgi_pass unix:/run/php/php8.3-fpm.sock;
    }
}
```

Percayai proxy di Daravel agar IP client (rate limit, log) dan scheme
diambil dari `X-Forwarded-*`, untuk header yang diisinya: nginx di atas
mengisi `X-Forwarded-For` dan `-Proto` serta meneruskan `-Host` dan `-Port`
milik klien (Caddy mengisi `-Host` juga: `for,proto,host`):

```bash
TRUSTED_PROXIES=127.0.0.1
TRUSTED_HEADERS=for,proto
```

Arahkan berdasarkan segmen path yang persis, bukan string prefix:
`/api/orders*` juga akan menangkap `/api/orders-archive`. Kedua framework
punya route health `/up`; biarkan monitoring memanggil setiap aplikasi di
port-nya masing-masing.

Mengembalikan sebuah endpoint cukup dengan mengubah satu baris di proxy,
karena kedua aplikasi tetap bekerja dengan data yang sama.
### Atau Daravel di depan
<!-- sha256:9961e76d413e -->

Tanpa proxy sendiri, Daravel bisa berdiri di depan Laravel: request yang
punya route di Daravel dijawab Daravel; selebihnya, apa pun method-nya,
diteruskan ke Laravel.

```dart
Application.configure(basePath: basePath)
    .withUpstream(url: 'http://127.0.0.1:8080')   // atau UPSTREAM_URL di .env
    // ...
```

Route baru di Daravel mengambil alih method dan path itu pada deploy
berikutnya, tanpa konfigurasi proxy yang perlu diubah. `GET /api/orders` di
Daravel tidak membuat `POST /api/orders` menjadi 405: request itu tetap
diteruskan ke Laravel. Body di-stream ke dua arah (upload dan download tidak
ditahan di memori), redirect, cookie (setiap `Set-Cookie`), dan body yang
terkompresi diteruskan apa adanya, dan `X-Powered-By` dihapus. Byte di luar
ASCII dalam header request tiba sebagai `%XX`, yang didekode PHP dalam cookie.
Satu jenis
body ditahan di memori: `POST` form atau multipart ke path yang punya route
`PUT`, `PATCH`, atau `DELETE` di Daravel dibaca seluruhnya untuk
mencari `_method`-nya, juga bila kemudian diteruskan ke Laravel. `bodyLimit`
route itu berlaku untuknya (yang terbesar), jadi upload ke Laravel di atasnya
mendapat `413`. Dengan `middleware.methodOverride = false` body itu juga
di-stream, sampai `HTTP_MAX_BODY`, dan `_method` tidak lagi dibaca.
Middleware global Anda sendiri yang membaca form multipart (`request.all()`) atau
`request.bodyStream()` menghabiskan body itu: request tersebut tidak diteruskan ke
Laravel, tetapi menjadi `500` dengan sebabnya di log (sejak 1.38.0). Panggil dulu
`await request.bytes()`, yang menyimpan body di memori, atau lewati path milik Laravel;
body JSON diteruskan apa adanya. Laravel menerima alamat klien di `X-Forwarded-For`, `-Proto`, `-Host`, dan `-Port`,
jadi percayai Daravel di middleware `TrustProxies` Laravel
(`$middleware->trustProxies(at: '127.0.0.1')`). Jika Laravel tidak
menjawab, klien menerima 502; jika terlalu lambat (`timeout:`, 60 detik),
504, dan koneksi ke Laravel ditutup, sehingga worker PHP-FPM yang macet
tidak terus sibuk untuk klien yang sudah pergi. Laravel punya 5 detik untuk
menerima koneksi, dan body respons yang berhenti mengalir selama `timeout`
mengakhiri respons. WebSocket tidak diteruskan.

### Bandingkan route yang sudah pindah dengan Laravel
<!-- sha256:d78649e8ef40 -->

Dengan Daravel di depan, route yang sudah pindah tetap bisa diperiksa terhadap
Laravel di bawah trafik nyata. Daravel menjawab klien, lalu memutar ulang sampel
request `GET` dan `HEAD` yang dijawabnya ke Laravel dan membandingkan keduanya.

```dart
.withUpstream(
  url: 'http://127.0.0.1:8080',
  shadowSampleRate: 0.01,                 // atau UPSTREAM_SHADOW_SAMPLE
  shadowIgnoreKeys: {'meta.took_ms'},     // atau UPSTREAM_SHADOW_IGNORE_KEYS
  shadowExcept: ['/orders/export'],
)
```

Yang dibandingkan adalah status, content type, dan untuk JSON: key, tipe, dan
panjang list, bukan nilainya, karena replay datang belakangan dan nilainya bisa
saja memang sudah berubah. `data.*.updated_at` mengabaikan key di setiap item list.
Perbedaan masuk ke log sebagai warning, dan ke `ShadowParityDrift` untuk listener
Anda, hanya berisi path dan tipe, tidak pernah nilai:

```dart
.withEvents((events) {
  events.listen<ShadowParityDrift>(report);
})
```

Untuk route yang jawabannya sama sekali tidak boleh berubah selama pindah,
`shadowCompare: ShadowCompare.bytes` (atau `UPSTREAM_SHADOW_COMPARE=bytes`)
membandingkan status, header, dan body byte demi byte. `Date`, `Server`,
`Content-Length`, header koneksi, dan `X-Request-Id` tidak ikut dibandingkan
(`shadowIgnoreHeaders` mengganti daftar itu). Cookie session dan CSRF Laravel
dibandingkan dari nama dan atributnya saja, karena nilainya selalu baru di setiap
jawaban. Laravel menamai cookie session menurut nama aplikasi
(`Str::slug(APP_NAME, '_').'_session'`), jadi daftar default, `XSRF-TOKEN` dan
`*_session`, mencocokkan setiap nama dengan akhiran itu; `shadowFreshCookies`
(atau `UPSTREAM_SHADOW_FRESH_COOKIES`, dipisah koma) menggantinya.
`shadowNormalizeKeys` menyebutkan, per request, key JSON yang nilainya
memang berbeda dan dikosongkan di kedua sisi, misalnya alamat klien yang
dikembalikan route:

```dart
.withUpstream(
  url: 'http://127.0.0.1:8080',
  shadowSampleRate: 0.01,
  shadowCompare: ShadowCompare.bytes,
  shadowNormalizeKeys: (request) =>
      request.path == '/api/v1/timezone' ? {'client_ip'} : const {},
)
```

Perbedaan byte berjenis `header` (dengan jumlah nilai di tiap sisi) atau `body`
(dengan kedua panjangnya), tidak pernah berisi nilai.

Klien tidak menunggu semua ini. Paling banyak `shadowMaxConcurrency` replay berjalan
bersamaan per isolate (`UPSTREAM_SHADOW_MAX_CONCURRENCY`, default 4), dan lebih dari
itu sampel dibuang, jadi Laravel tidak pernah menerima lebih dari itu dari Daravel.
Replay membawa `X-Daravel-Shadow: 1` dan tidak pernah diputar ulang.

Replay membawa cookie dan `Authorization` klien, dan benar-benar dijalankan di
Laravel. `GET` yang menghitung view akan menghitungnya dua kali, dan di session
bersama bisa menghabiskan flash message. Masukkan path seperti itu ke
`shadowExcept`, dan mulai dari rate kecil.

### Progres
<!-- sha256:643101449942 -->

`dartisan route:diff` membandingkan route Laravel dengan route Daravel:
mana yang sudah dijawab Daravel, mana yang masih diteruskan ke Laravel, dan
mana yang hanya ada di Daravel. Nama parameter tidak berpengaruh (`{order}`
cocok dengan `{id}`).

```bash
dart run bin/dartisan.dart route:diff --laravel=/var/www/shop     # menjalankan php artisan route:list --json
dart run bin/dartisan.dart route:diff --laravel-json=routes.json  # output yang sudah disimpan
dart run bin/dartisan.dart route:diff --laravel=/var/www/shop --json
dart run bin/dartisan.dart route:diff --laravel=/var/www/shop --by-prefix
```

## 5. Pekerjaan latar belakang
<!-- sha256:73fab1e355a6 -->

- **Queue.** Kedua sisi bisa memakai tabel `jobs`, tetapi masing-masing
  hanya menjalankan job miliknya. Worker Daravel melewati job Laravel tanpa
  menyentuhnya. Worker Laravel akan menggagalkan job Daravel, jadi beri
  Daravel nama queue sendiri (`Queue.dispatch(job).onQueue('daravel')`,
  `dartisan queue:work --queue=daravel`).
- **Scheduler.** Pindahkan task terjadwal dengan menghapusnya dari
  `routes/console.php` dan menambahkannya ke jadwal Daravel dalam deploy
  yang sama, agar tidak pernah berjalan dua kali.
- **Cache.** Laravel menyimpan nilai yang di-serialize PHP, Daravel
  menyimpan JSON. Pisahkan prefix-nya (langkah 1).

## 6. Selesai
<!-- sha256:e11c639b6b75 -->

Ketika proxy tidak lagi mengirim apa pun ke Laravel, jadikan Daravel
pemilik skema (langkah 2: beri migrasinya nama yang tercatat di Laravel,
atau insert baris yang sesuai), pindahkan scheduler dan queue worker, lalu
hapus blok `handle` / `location` untuk Laravel. Lihat
[Deployment](deployment.md) untuk menjalankan Daravel sendirian.

## Aplikasi Laravel 8 dan 9
<!-- sha256:57a0d1b89af1 -->

Semua yang di atas berlaku; empat hal berbeda untuk aplikasi yang tidak
pernah di-upgrade ke Laravel 10 atau lebih baru, dipelajari dari port nyata
sebuah aplikasi Laravel 8.83 di MariaDB:

- **Body error.** Set `COMPAT_LARAVEL_VERSION=8` (atau `9`) agar pesan
  validasi, ringkasan 422, dan pesan 404/405 sama dengan yang sudah di-parse
  client aplikasi ([Koeksistensi dengan Laravel](laravel-coexistence.md#versi-laravel-yang-lebih-lama)).
- **Strict mode MySQL.** Laravel men-set `sql_mode` pada setiap koneksi;
  `'strict' => false` di `config/database.php` lama meloloskan insert tanpa
  semua nilai `NOT NULL`. Tirukan dengan `DB_STRICT=false` (atau
  `DB_SQL_MODES`), atau strict mode default MariaDB menolak baris yang
  diterima aplikasi Laravel ([Database](database.md)).
- **State yang disimpan di static.** PHP melupakan semuanya di antara
  request, sehingga sebuah port cenderung menyimpan apa yang Laravel taruh
  di `Cache::remember`, rate limiter, atau blacklist JWT ke field static.
  Setiap worker isolate punya salinan static sendiri, dan hilang setelah
  restart. Pakai penyimpanan bersama yang sama seperti yang dipakai Laravel:

  ```dart
  // Laravel: Cache::remember('config.maintenance_banner', 600, fn () => ...)
  final showMaintenanceBanner = await Cache.remember<bool>(
    'config.maintenance_banner',
    10.minutes,
    () => Setting.where('key', 'maintenance_banner').exists(),
  );
  // Laravel: RateLimiter::tooManyAttempts('search:'.$ip, 5)
  final limiter = App.make<RateLimiter>();
  // Laravel: JWTAuth::invalidate($token) -> blacklist di cache
  await Auth.jwtGuard().invalidate(token);
  ```

  Dengan `CACHE_STORE=database` (tabel `cache` Laravel) nilainya bertahan
  saat restart dan sampai ke scheduler, seperti cache file Laravel;
  `dartisan lint` melaporkan static yang mengumpulkan state
  (`no_mutable_static_in_app`).
- **Envelope respons terenkripsi.** Aplikasi yang membungkus JSON dengan
  `openssl_encrypt(..., 'aes-256-cbc')` berkunci statis tetap berjalan
  dengan mode AES-CBC dari `daravel_teobiefy` ([teobiefy](teobiefy.md));
  endpoint baru sebaiknya memakai protokol X25519-nya.

## Migrasi berbantuan AI (MCP)
<!-- sha256:4fe844141bb8 -->

Daravel tidak punya transpiler Laravel-ke-Dart, dan tidak ada rencana
membuatnya: agen coding yang membaca kedua aplikasi apa adanya mem-port
sebuah endpoint lebih setia daripada generator kode, dan langkah-langkah di
atas menjaga setiap port cukup kecil untuk di-review. Agen mendapat
faktanya dari proyek itu sendiri:

1. `dartisan adopt ../shop` ([langkah 1](#1-bagikan-secret-dan-database))
   menghubungkan proyek Daravel ke database dan key aplikasi Laravel.
2. `dartisan mcp:install` mendaftarkan `dartisan mcp:serve` di `.mcp.json`
   dan menulis konvensi proyek untuk agen
   ([Agen AI coding](dartisan.md#agen-ai-coding-mcp)). Agen lalu bertanya
   ke aplikasi, bukan menebak: `routes`, `schema`, `models`, `db_query`
   (satu statement read-only), `conventions`, dan `docs_search`; bila
   dijalankan dengan `--allow-write`, `run_command` menjalankan `make:*`,
   `model:sync`, `request:sync`, `names:sync`, `route:diff --laravel-json`,
   dan `test`.
3. `withUpstream` ([Atau Daravel di depan](#atau-daravel-di-depan)) tetap
   meneruskan setiap route yang belum pindah ke Laravel, dan
   [`dartisan route:diff`](#progres) menampilkan apa yang tersisa.
4. Route yang sudah pindah diperiksa dua kali: terhadap format wire Laravel
   di test ([Test konformansi](testing.md#test-konformansi)), dan terhadap Laravel sendiri di bawah
   trafik nyata ([Bandingkan route yang sudah pindah dengan Laravel](#bandingkan-route-yang-sudah-pindah-dengan-laravel)).

Satu putaran yang lazim: agen membaca controller Laravel beserta test-nya,
bertanya ke `routes` dan `schema` apa yang sudah ada di sisi Daravel,
membangkitkan model dan form request dengan `run_command`, menulis handler,
lalu menjalankan `test`. Anda me-review diff satu endpoint.
