<!-- source: architecture.md -->
<!-- sha256:2b1b60f1405d -->
# Arsitektur

Daravel mempertahankan konsep Laravel dan mengubah mekanisme yang tidak bisa
dibagi oleh bahasa bertipe statis yang dikompilasi ahead-of-time dengan PHP.

## Siklus hidup request
<!-- sha256:1f7821b0309c -->

1. `bin/server` membangun aplikasi dari `createApp()` di
   `bootstrap/app.dart` dan mem-boot-nya: environment, konfigurasi bertipe
   beserta validasinya, binding container, service provider, route.
2. Setiap request berjalan di scope-nya sendiri (di bawah), melewati
   middleware global, router radix-tree, middleware route, dengan route
   model binding setelah `auth` dan `throttle`, validasi yang dideklarasikan (`.validates()`), lalu handler.
3. Hasil handler menjadi respons: `Response`, resource, model, map atau list
   (JSON), string (teks), atau `null` (200, kosong).
4. Setelah respons ditulis, terminable middleware dan callback
   `request.defer()` dijalankan.

`404`, `405` (dengan `Allow`), `HEAD`, dan `OPTIONS` berperilaku seperti di
Laravel, dan exception dirender sebagai body error JSON dari Laravel.

## Service container
<!-- sha256:d9992fc94af6 -->

`Container` mengikat service sebagai singleton, scoped (satu per request,
job, atau command), atau factory transient. Service provider punya dua fase
seperti di Laravel:

<!-- include: packages/daravel/test/docs/foundation_examples_test.dart#architecture-provider -->
```dart
final class BillingServiceProvider extends ServiceProvider {
  const BillingServiceProvider();

  @override
  void register(Container container) {
    container.singleton<PaymentGateway>((c) => StripeGateway(c.make<Env>()));
  }

  @override
  Future<void> boot(Container container) async {
    // Every provider has registered; resolving is safe here.
  }
}
```
<!-- /include -->

Apa yang dimulai di `boot()` dihentikan di `shutdown()`:

<!-- include: packages/daravel/test/docs/foundation_examples_test.dart#architecture-provider-shutdown -->
```dart
final class ExchangeRateServiceProvider extends ServiceProvider {
  Timer? _refresh;

  @override
  void boot(Container container) {
    _refresh = Timer.periodic(
      const Duration(minutes: 5),
      (_) => unawaited(container.make<ExchangeRates>().refresh()),
    );
  }

  @override
  void shutdown(Container container) => _refresh?.cancel();
}
```
<!-- /include -->

`shutdown()` berjalan saat aplikasi berhenti, dan juga saat provider
berikutnya, atau langkah boot sesudahnya, gagal. Yang dipanggil hanya
provider yang `boot()`-nya selesai, mulai dari yang terakhir, selagi
database, cache, dan logger masih bisa dipakai. Provider yang gagal di
tengah `boot()`-nya sendiri harus melepas sendiri apa yang sudah dimulainya.
Apa yang disimpan provider di field-nya adalah milik satu aplikasi, jadi
buat provider itu di `createApp()` seperti di atas, jangan dipakai bersama.

Apa yang dibuka sebuah binding saat pertama kali di-resolve, dan apa yang
masih harus ditulis di akhir, tempatnya di hook `withShutdown`, yang juga
berjalan saat boot tidak selesai:

<!-- include: packages/daravel/test/docs/foundation_examples_test.dart#architecture-shutdown -->
```dart
// bootstrap/app.dart
.withShutdown((c) async => c.resolved<AuditTrail>()?.flush())
.withShutdown(
  (c) async => c.resolved<SearchClient>()?.close(),
  phase: ShutdownPhase.close,
)
```
<!-- /include -->

`c.resolved<T>()` memberikan singleton yang sudah dibuat, dengan tipe yang
dipakai saat binding, dan null kalau belum pernah dibuat. Aplikasi berhenti
dengan urutan ini, apa pun urutan pemanggilan di `bootstrap/app.dart`:

1. timer dan loop dari `runDetached`, lalu semua provider: tidak ada lagi
   yang menghasilkan pekerjaan baru;
2. hook `ShutdownPhase.flush` (bawaan), yang menulis atau mengirim sisanya
   selagi semua client masih terbuka;
3. client milik framework (broadcasting, mail, HTTP), lalu hook
   `ShutdownPhase.close`, yang menutup sebuah client;
4. koneksi database, lalu logger. Sebuah log handler masih boleh menulis
   baris-baris terakhirnya ke database saat ditutup: koneksi yang dibukanya
   untuk itu ditutup sesudahnya, dalam batas `SHUTDOWN_TIMEOUT`. Ini tidak
   berlaku setelah boot gagal dan koneksinya ditutup: log yang ditulis sesudah
   itu tidak sampai ke database.

Pekerjaan yang masih berjalan sesudahnya, misalnya job yang melewati
timeout-nya, mendapat `StateError` ("the application has shut down") saat
meminta koneksi database atau Redis: koneksi itu tidak akan ditutup oleh siapa
pun lagi. Untuk Redis ini berlaku sejak langkah 3, saat
`withRedis()` menutupnya, jadi hook yang menulis ke Redis tempatnya di
langkah 2, dan log handler yang menulis ke Redis memerlukan hook seperti itu
untuk baris-baris terakhirnya.

Di dalam satu fase, hook yang ditambahkan terakhir berjalan lebih dulu. Ini
penting untuk dua hook fase pertama yang saling memakai: dengan `withPulse()`
sebelum `withHorizon()`, Pulse masih mencatat query lambat dari penulisan
terakhir Horizon.

Provider atau hook yang melempar error tidak menghalangi yang lain:
`Application.shutdown()` melempar error pertama setelah semuanya berjalan, dan
mencatat sisanya di log. Kalau boot-nya sendiri yang gagal, atau server
menolak untuk mulai, error itulah yang terlihat. Apa yang sudah dibuka
diberi waktu sepuluh detik untuk ditutup, dan setiap langkah yang tersisa
sesudahnya setengah detik lagi. Worker isolate yang belum siap dalam
`SERVER_READY_TIMEOUT` langsung dihentikan tanpa semua ini; yang boot-nya
gagal mendapat dua belas detik.

`DeferredServiceProvider` mendaftarkan binding-nya saat salah satu tipenya
pertama kali di-resolve.

Untuk sedikit binding, `withBindings` menghemat kelas provider. Memanggil
container (`c()`) me-resolve tipe apa pun yang dibutuhkan argumennya,
sehingga factory tidak perlu menyebut tipe, dan `inject()` (`resolve()`
dari Laravel) melakukan hal yang sama di kode aplikasi:

<!-- include: packages/daravel/test/docs/foundation_examples_test.dart#architecture-bindings -->
```dart
// bootstrap/app.dart
.withBindings((c) {
  c.singleton((c) => StripeGateway(c())); // c() → Env
  c.singleton((c) => OrderService(c(), c())); // → StripeGateway, Logger
  c.scoped((c) => RequestAudit(c())); // → this request
})
```
<!-- /include -->

Dan di kode aplikasi:

<!-- include: packages/daravel/test/docs/foundation_examples_test.dart#architecture-inject -->
```dart
final class OrderController {
  OrderController({OrderService? orders}) : orders = orders ?? inject();
  final OrderService orders; // a fake in unit tests
}
```
<!-- /include -->

`withBindings` berjalan setelah binding milik framework, sehingga bisa
menggantinya, dan sebelum provider register, sehingga provider bisa memakai
service-nya. `maybeInject<T>()` mengembalikan `null` bila tidak ada yang
di-bind. Container ini bukan `get_it`: service scoped hidup di zone milik
request, sehingga request yang berjalan bersamaan tidak pernah melihat
instance milik yang lain.

Singleton dibuat oleh request pertama yang membutuhkannya, dan semua request
berikutnya mendapat instance yang sama. Karena itu factory-nya tidak bisa
mengambil apa pun yang menjadi milik request pertama tadi: service scoped,
`Request.current`, user, session, nilai `Context`, atau locale yang dipilih
request itu. Factory tersebut mendapat `ScopeRequiredException` yang menyebut
keduanya. Apa yang dibuat factory lewat `bind` dihitung sebagai bagian dari
singleton. Ada dua jalan keluar: daftarkan service itu dengan `scoped` juga,
atau biarkan ia menyimpan container dan bertanya saat dipakai:

<!-- include: packages/daravel/test/docs/foundation_examples_test.dart#architecture-singleton-scope -->
```dart
/// A singleton: it keeps the container, not this request's audit.
final class Invoices {
  Invoices(this._container);
  final Container _container;

  String paidBy() => _container.make<RequestAudit>().request.ip;
}

// .withBindings((c) => c.singleton(Invoices.new))
```
<!-- /include -->

`singleton(factory, keepsScoped: true)` mengizinkannya untuk satu binding:
semua request berikutnya lalu mendapat apa yang dimiliki request pertama. Factory
`async` harus meminta service scoped-nya sebelum `await` pertamanya: sesudah itu
scope request pertama mungkin sudah berakhir, dan memintanya melempar `StateError`.

Pekerjaan yang dimulai factory dan ditinggalkan berjalan, misalnya isi fungsi
`async` setelah `await` pertamanya, timer, atau stream yang ia dengarkan, tidak
punya scope: service scoped ditolak juga di sana, `Request.current` bernilai
`null`, baris log tidak punya request id, dan pekerjaan itu tidak ikut dibatalkan
bersama request pertama. Pemanggilan yang tanpa scope akan menulis untuk seluruh
isolate, seperti `Context.add` atau `setCurrentLocale`, melempar `StateError`.
Pekerjaan itu tetap berada di dalam transaksi request tersebut, bila ada, dan
selama ia berjalan, hasil yang dikembalikan request itu tetap tertahan di memori.
Karena itu loop atau stream yang hidup selama proses berjalan tempatnya di
`runDetached`, yang tidak melakukan keduanya.

Singleton yang berupa `Future` dibuat satu kali, juga untuk request yang
memintanya saat ia belum selesai. Bila gagal, setiap request yang menunggunya
mendapat error-nya, dan request berikutnya yang meminta membuatnya lagi. `Future`
itu harus dibuat oleh factory sendiri atau diambil dari container. `Future` yang
sudah dibuat sebelumnya, misalnya saat aplikasi dimulai, tidak memberi tahu
request bila gagal, dan request itu terus menunggu: jalankan pekerjaan seperti itu
di dalam `SharedResult`, lalu kembalikan `value`-nya.

`dartisan doctor` menemukan singleton seperti ini sebelum ada request yang
mengalaminya. Ia membuat setiap singleton yang terdaftar, di dalam request
buatannya sendiri, dan gagal untuk setiap yang ditolak, beserta file dan baris yang
memintanya, jadi `doctor --production` sebelum deploy berhenti di situ. Factory yang membuka
koneksi atau memulai sesuatu juga melakukannya di `doctor`. Pengecekan yang sama
di test aplikasi Anda:

<!-- include: packages/daravel/test/docs/foundation_examples_test.dart#architecture-singleton-check -->
```dart
test('no singleton takes what belongs to one request', () async {
  final failed = await app.buildSingletons();
  expect(failed.values.whereType<ScopeRequiredException>(), isEmpty);
});
```
<!-- /include -->

Tidak ada middleware yang berjalan untuk request itu, jadi ia tidak punya
session, user, locale, atau nilai `Context`: baca sendiri factory yang memintanya
hanya kalau ada. Singleton yang gagal dibuat karena alasan lain menjadi catatan
di `doctor` dan tidak menggagalkannya: key yang tidak diatur di sana, atau tipe
yang tidak didaftarkan siapa pun. Perhatikan yang kedua: kalau tipe itu
dimasukkan middleware ke request, seperti `Session`, singleton tersebut ditolak
di request yang sebenarnya.

## Zone sebagai pengganti state global
<!-- sha256:fc60c118e307 -->

Request PHP dimulai dari proses yang kosong; server Dart menangani banyak
request sekaligus dalam satu proses. Daravel memberi setiap request, job di
queue, dan console command scope-nya sendiri yang disimpan di `Zone` Dart
(`Container.runScoped`). Facade seperti `Auth`, `DB`, `Cache`, dan `Log`
me-resolve dari zone saat ini lebih dulu, sehingga user yang sedang login,
request id di baris log, atau transaksi yang aktif tetap milik request yang
sedang berjalan, bahkan ketika request lain sedang tertahan di sebuah
`await`.

Pekerjaan yang dimulai sebuah request tanpa ditunggu dengan `await` (timer,
future, stream yang didengarkan) tetap memakai scope request itu, bukan scope
request lain yang kebetulan sedang berjalan. Scope berakhir setelah jawaban
dikirim dan `terminate()` selesai. Sesudah itu service scoped, `Auth`, dan
`Context` melempar `StateError`, `Request.current` bernilai `null`, locale
kembali ke locale aplikasi, dan baris log tidak punya request id. Baca dulu apa
yang dibutuhkan pekerjaan itu sebelum memulainya lalu teruskan nilainya, atau
dispatch sebuah job, yang ikut membawa `Context`. Untuk pekerjaan yang berjalan
selama proses hidup, pakai `runDetached`: sejak awal ia tidak punya scope. Jangan
panggil `App.setLocale` di sana: di luar scope, yang berubah adalah locale
aplikasi.

Transaksi memakai mekanisme yang sama: `DB.transaction` menaruh executor-nya
di zone, pemanggilan bersarang menjadi savepoint, dan job di queue atau
event `dispatchAfterCommit` menunggu commit terluar.

## Tanpa reflection, registry eksplisit
<!-- sha256:b3240c758261 -->

Biner AOT tidak punya `dart:mirrors`, dan compiler membuang kode yang tidak
di-import siapa pun. Apa yang ditemukan Laravel dengan memindai folder
menjadi list eksplisit di `bootstrap/`: `migrations.dart`, `seeders.dart`,
`jobs.dart`, `policies.dart`, `listeners.dart`, dan `commands.dart`.
`dartisan make:*` merawatnya, dan `dartisan lint` melaporkan file yang
tertinggal dari registry-nya (kecuali policy dan listener: periksa keduanya
sendiri).

## Import
<!-- sha256:284b87ca2f3e -->

`package:daravel/daravel.dart` mengekspor seluruh framework. File yang hanya
membutuhkan satu area, atau yang namanya sendiri bertabrakan dengan nama di
barrel (`JwtException`, `UniqueRule`, `ModelNotFoundException`, atau
`CorsMiddleware` milik aplikasi), mengimpor subset-nya saja:
`package:daravel/foundation.dart` (application, container, konfigurasi,
facade, logging), `package:daravel/http.dart` (request, response,
middleware, routing), `package:daravel/database.dart` (query builder, ORM,
schema, seeding), `package:daravel/auth.dart`, dan
`package:daravel/validation.dart`. Semuanya mengekspor deklarasi yang sama
dengan barrel, sehingga `hide` pada import penuh juga bisa dipakai:
`import 'package:daravel/daravel.dart' hide JwtException;`.

## Konkurensi
<!-- sha256:04e9633087c1 -->

Dengan `APP_ISOLATES=N` (atau `serve --isolates=N`), supervisor menjalankan
N worker isolate yang berbagi satu port. Supervisor menunggu setiap worker
siap, menjalankan ulang worker yang crash (dan keluar bila crash terus
berulang), dan saat `SIGTERM` membiarkan request yang sedang berjalan
selesai dalam `SHUTDOWN_TIMEOUT`.

Isolate tidak berbagi memori, jadi state yang harus berlaku untuk seluruh
proses dijaga oleh coordinator di main isolate milik supervisor, dan worker
mengiriminya pesan: rate limit (`throttle:60,1` berarti 60 per menit untuk
seluruh server, bukan per worker), penyimpanan cache `process`, atomic
lock, dan metrik yang digabung. Setiap store
mendeklarasikan scope-nya (`isolate`, `process`, atau `cluster`); rate
limit yang store-nya tidak tersedia dihitung sendiri oleh server, lock gagal
tertutup.

State itu milik satu proses. `StateScope.process` cocok untuk satu server
atau container yang diskalakan dengan `APP_ISOLATES=N`: setiap worker
berbagi rate limit serta lock dan nilai di cache store `process`, tanpa
Redis (store `process` adalah `CACHE_STORE` bawaan; store `memory` dimiliki
tiap worker sendiri).
Beberapa container atau server (Kubernetes, Cloud Run) masing-masing punya
coordinator sendiri, sehingga limit 60 menjadi 60 per replika dan sebuah
lock hanya berlaku di salah satunya. Di sana state harus ber-scope
`cluster`: arahkan `CACHE_STORE`, `CACHE_LIMITER`, dan
`QUEUE_UNIQUE_LOCK_STORE` ke `database`, atau ke `redis` dengan
`daravel_redis`. Beberapa proses di satu server (`APP_PROCESSES` di atas 1)
juga replika, dan server menolak menjalankannya sampai ketiganya dipakai
bersama (lihat [Deployment](deployment.md#beberapa-proses)).

## Waktu
<!-- sha256:faf8f86763d1 -->

Waktu domain (timestamp, kedaluwarsa token dan cache, jadwal, signed URL)
membaca `Clock.now()`, sehingga test bisa membekukan atau menggesernya
dengan `freezeTime()` dan `travel()`.
