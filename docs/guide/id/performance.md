<!-- source: performance.md -->
<!-- sha256:4e18826f9ce2 -->
# Performa

Daravel tidak membuat klaim performa tanpa angka yang bisa direproduksi.
Harness di `bench/` mem-build server secara AOT lalu mengukurnya:

```bash
cd bench
dart run bin/bench.dart --duration=10 --isolates=1,4 --out=results.json
```

Harness ini melaporkan request per detik dan latensi p50/p95/p99 untuk:

1. `GET /ping` (overhead framework),
2. JSON ditambah satu query,
3. validasi ditambah insert di dalam transaksi,
4. eager loading dua relasi,
5. route yang di-throttle (biaya coordinator),
6. login (bcrypt di compute pool),
7. upload multipart 64 KB, di-parse dan dibaca,
8. respons SSE berisi sepuluh event, dibaca sampai selesai,
11. overload: skenario 2 di bawah koneksi yang jauh lebih banyak daripada
    yang bisa dilayani worker, tanpa batas, tanpa setelan apa pun (yang
    dilakukan server dengan sendirinya di production), dengan
    `HTTP_MAX_IN_FLIGHT`, dan dengan tambahan `HTTP_MAX_QUEUE_DELAY` (lihat
    [Deployment](deployment.md#load-shedding)), dengan client yang langsung
    mencoba ulang (closed loop),
12. empat server yang sama pada laju kedatangan tetap 1,5 kali kapasitasnya,
    dari client yang tidak mencoba ulang (open loop, kasus yang memang
    menjadi tujuan load shedding),

ditambah microbenchmark Zone/facade, waktu startup, dan RSS saat idle untuk
setiap jumlah isolate. Setiap skenario juga dinyatakan relatif terhadap
server `dart:io` polos yang diukur di run yang sama; workflow nightly gagal
bila rasio itu turun lebih dari 10% dibanding `bench/baseline.json`.
`--engine=native` mengukur
[engine native](deployment.md#engine-http-native-eksperimental), bukan yang
di atas `dart:io`; workflow nightly mengukur keduanya.

Target internal (bukan janji publik): `/ping` dalam rentang 25% dari
`dart:io`, throttling menambah paling banyak 100 µs waktu layanan per
request, dan empat isolate memberi setidaknya tiga kali throughput satu
isolate di mesin dengan 4 core atau lebih. Lihat
[bench/README.md](https://github.com/daravel-dev/daravel/blob/main/bench/README.md)
untuk metodologinya.

## Aplikasi Anda di bawah beban
<!-- sha256:d47fc7c11707 -->

`bench/` mengukur framework. `dartisan test:stress` mengukur aplikasi Anda,
di mana pun aplikasi itu berjalan (lokal, DDEV, staging): perintah ini
mencari skenario yang tersedia di aplikasi, melakukan warm-up, mengirim
beberapa round request lewat beberapa koneksi dan client isolate, lalu
melaporkan throughput antar-round (rata-rata ± standar deviasi) serta
latensi p50/p95/p99.

```bash
dartisan serve                                   # di terminal lain
dartisan test:stress --rounds=5 --requests=2000 --concurrency=50
dartisan test:stress --url=https://shop.ddev.site --path=/api/products
```

| Skenario | Request | Yang diharapkan |
|---|---|---|
| `health` | `GET /up` | 200 |
| `ping` | `GET /api/ping` | 200 |
| `not_found` | route yang tidak ada | 404 |
| `auth_me` | `GET /api/auth/me` dengan token user yang didaftarkannya (`stress_…@example.test`) | 200 |
| `rate_limit` | login gagal untuk satu email | 422, lalu 429 |
| `custom_N` | setiap `--path`, `GET` kecuali `--method` menyebut lain | 200, atau `--expect` |
| nama Anda | setiap skenario `--scenario-file` | `expect`-nya |

Hanya skenario yang dijawab aplikasi yang dijalankan; `--scenario=ping,auth_me`
memilih sebagian, dengan nama di atas dan nama dari `--scenario-file`.
Setiap 5xx, request tanpa response, atau status yang tidak diharapkan
menggagalkan run (exit 1), begitu juga `--max-p95=150` (milidetik) dan
`--min-rps=500`, sehingga perintah ini bisa menjadi performance gate di CI.
Skenario login hanya dinilai dari status-nya, karena hashing password
memang sengaja membuatnya lambat.

Redirect tidak diikuti, di skenario mana pun: status 3xx itulah yang
diukur, sehingga route yang me-redirect menggagalkan run kecuali
skenarionya mengharapkan status itu (`--expect=302`). Untuk mengukur
halaman tujuannya, berikan path halaman itu. Probe yang mencari skenario
juga tidak mengikuti redirect: `/up` yang me-redirect membuat `health`
dilewati, dengan catatan yang menyebut status-nya (arahkan `--url` ke
alamat tujuan redirect itu), dan pendaftaran yang me-redirect membuat
`auth_me` dilewati, juga dengan catatan. Sebelum 1.29, request GET
mengikuti redirect, begitu juga POST yang dijawab 303: halaman tujuannya
yang diukur, dan `Accept` serta `Content-Type` ikut terkirim ke sana
(`Authorization` dan `Cookie` hanya pada origin yang sama).

Route `--path` menerima `--method`, `--header="Name: value"` (bisa
diulang), `--body` atau `--body-file`, dan `--expect=201` (bisa diulang
atau dipisah koma). Route itu mengirim `Accept` dan `Content-Type:
application/json` kecuali sebuah `--header` menggantinya, sehingga route di
balik autentikasi bisa dibebani dengan token Anda sendiri:

```bash
dartisan test:stress --scenario=custom_1 --path=/api/posts \
  --header="Authorization: Bearer $TOKEN"
dartisan test:stress --scenario=custom_1 --path=/api/posts --method=POST \
  --header="Authorization: Bearer $TOKEN" --body='{"title": "Hi"}' --expect=201
```

Beberapa request yang berbeda ditulis dalam file JSON,
`--scenario-file=stress.json`. Setiap skenario punya `name` (paling banyak
64 huruf, angka, `_`, `.` dan `-`, bukan salah satu nama di atas) dan
`path` yang diawali `/`; `method` (`GET`), `headers`, `body` (string
dikirim apa adanya, nilai JSON lain di-encode), `expect` (satu status atau
list; `200`) dan `description` bersifat opsional. Key lain ditolak,
sehingga salah ketik `expect` tidak lolos diam-diam; tidak ada bobot,
karena setiap skenario menjalankan round-nya sendiri. Opsi `--header` juga
berlaku untuk skenario ini, di bawah `headers` miliknya sendiri, sehingga
token tidak perlu ada di file; `--method`, `--body`, `--body-file` dan
`--expect` hanya berlaku untuk `--path`, dan ditolak tanpa `--path`:

```json
{
  "scenarios": [
    {"name": "posts_index", "path": "/api/posts"},
    {"name": "posts_store", "method": "POST", "path": "/api/posts",
     "body": {"title": "Hi"}, "expect": [201]}
  ]
}
```

```bash
dartisan test:stress --scenario-file=stress.json \
  --header="Authorization: Bearer $TOKEN"
```

Setiap request tetap di scheme, host, dan port `--url`: `--path` atau
`path` dari file yang mengarah ke tempat lain (`//other.test/`,
`https://other.test/`) ditolak, begitu juga path yang memuat spasi,
karakter kontrol, atau backslash. Nama header adalah token paling banyak 64
huruf, angka, dan `` !#$%&'*+-.^_`|~ ``, nilainya ASCII yang bisa dicetak atau tab;
`Content-Length` dan `Transfer-Encoding` diatur oleh client, dan request
`HEAD` tidak menerima body. Header tanpa titik dua, method yang tidak
dikenal, status di luar 100 sampai 599, file yang tidak ada, dan file yang
isinya tidak seperti ini juga ditolak (exit 64), semuanya sebelum request
apa pun. Pesannya menyebut opsi, skenario, dan field-nya, tidak pernah
nilai sebuah header, dan menyebut header, key, atau skenario menurut
posisinya kecuali namanya lolos aturan di atas.

`--json=report.json` menyimpan hasil, target, serta method, path, status
yang diharapkan, dan header setiap skenario; body tidak disimpan. Hanya
nilai `Accept`, `Accept-Encoding`, `Accept-Language`, `Content-Type`, dan
`User-Agent` yang ditulis; nilai header lain, termasuk `Authorization` dan
`Cookie`, ditulis `[redacted]`, dan output terminal tidak pernah
menampilkan nilai sebuah header.
`--export-public=benchmarks.json` menulis apa yang boleh dipublikasikan:
statistik per skenario, status per kelas (`2xx`, `4xx`), pengaturan, serta
sistem operasi, jumlah CPU, dan versi Dart dan Daravel. File ini dibangun
dari daftar field yang diizinkan, sehingga URL, host dan port, token, user
sintetis, route `--path`, serta path, header, dan body `--scenario-file`
tidak mungkin masuk; nama skenarionya masuk, jadi beri nama yang boleh
dipublikasikan. Sebelum mempublikasikan sebuah angka, sebutkan apa yang
menghasilkannya: mesinnya, apakah load generator berbagi mesin yang sama,
dan berapa round.

Angka-angka ini milik satu server: coordinator di balik throttle, lock, dan
cache `process` berjalan di proses yang sama. Di balik beberapa replika,
store itu ber-scope `cluster` (`daravel_redis` atau database, lihat
[Arsitektur](architecture.md)), dan setiap panggilan ke sana memakan satu
round trip jaringan yang tidak diukur benchmark ini.

## Model dan resource di dalam respons
<!-- sha256:157baf4f57e6 -->

Kembalikan model, koleksi, paginator, dan `JsonResource` apa adanya:

```dart
router.get('/chirps', (_) => Chirp.query().with_(['author']).paginate());
```

Model yang dikembalikan menulis JSON-nya langsung ke respons tanpa membuat
map dari `toJson()` lebih dulu, dan JSON-nya sama. `hidden`, `visible`,
`appends`, cast, dan accessor tetap berlaku. Tiga hal perlu diketahui untuk
route yang sering menjawab:

- **Memanggil `toJson()` sendiri tetap membuat map itu.** Kembalikan model
  atau halamannya, bukan `model.toJson()`.
- **Kelas model yang meng-override `toJson` atau `getAttr` ditulis melalui
  method itu**, jadi kode Anda selalu berlaku. Biayanya sebesar biaya map
  tersebut. `hidden`, `appends`, atau `JsonResource` sering kali memberi hasil
  yang sama dengan biaya lebih kecil.
- **Accessor bisa berjalan dua kali ketika sebuah model tidak bisa ditulis.**
  Jika accessor melempar exception, atau memberi nilai yang tidak punya bentuk
  JSON, model ditulis ulang melalui `toJson()` agar error-nya sama dengan yang
  diberikan method itu. Accessor sebelum yang gagal lalu berjalan untuk kedua
  kalinya. Accessor sebaiknya hanya menghitung sebuah nilai: jangan mencacah,
  mengirim, atau menyimpan apa pun di dalamnya.

## Dibandingkan dengan Laravel
<!-- sha256:35ff9d4b2ec9 -->

Perbandingan kedua engine Daravel dengan Laravel 12 (Octane dan klasik),
Laravel Go, dan Laravel Rust pada skenario yang sama, beserta metode, hasil,
dan cara mereproduksinya, ada di halaman tersendiri:
[Benchmark](benchmarks.md).
