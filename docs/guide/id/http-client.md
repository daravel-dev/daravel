<!-- source: http-client.md -->
<!-- sha256:580055349c1f -->
# HTTP client

`Http` mengirim request keluar ke payment gateway, API pesan, dan layanan
lain, dengan API `Http::` dari Laravel. `Http` memakai satu client `dart:io`
per aplikasi dengan pool koneksi, sehingga koneksi dipakai ulang.

<!-- include: packages/daravel/test/docs/security_examples_test.dart#http-client-request -->
```dart
Future<Object?> createCharge(String apiKey) async {
  final response = await Http.withToken(apiKey)
      .baseUrl('https://api.example.com')
      .timeout(10.seconds)
      .retry(3, delay: 200.milliseconds)
      .acceptJson()
      .post('/v1/charges', json: {'amount': 5000, 'currency': 'idr'});

  response.throwIfFailed(); // RequestException on 4xx/5xx
  return response.json('id'); // dot paths: response.json('data.0.id')
}
```
<!-- /include -->

- Request: `get` dan `head` (dengan `query:`), `post`, `put`, dan `patch`
  (dengan `json:`, `form:`, atau `body:` mentah), `delete`.
- Opsi: `baseUrl`, `withHeaders`, `withToken`, `withBasicAuth`,
  `withUserAgent`, `accept` / `acceptJson`, `asForm` (mengirim map `json:`
  sebagai form; list dan map di dalamnya menjadi `items[0][price]=…`,
  boolean menjadi `1` atau `0`, dan `null` tidak dikirim, seperti dari
  Laravel), `timeout` (default 30 detik, seperti di Laravel: satu
  tenggat untuk koneksi, pengiriman, dan pembacaan seluruh body; begitu
  lewat, koneksi ditutup), `maxResponseSize(bytes)` (default 32 MiB,
  `HttpClientFactory.maxResponseBytes`; body yang lebih besar melempar
  `ResponseTooLargeException` dan menutup koneksi, `null` untuk tanpa
  batas), `withoutRedirecting()` (redirect dikembalikan sebagai respons;
  secara default sampai lima redirect diikuti, ke host mana pun: milik
  `get` dan `head`, serta `303` dari `post`, dengan `GET`).
- Bila redirect menuju origin lain, `Authorization` dan `Cookie` tidak ikut
  dikirim. Header lainnya tetap ikut, seperti di Laravel, termasuk yang berisi
  rahasia seperti `X-Api-Key`: kirim request semacam itu dengan
  `withoutRedirecting()`. Body request tidak pernah diteruskan.
- Sebuah request ikut dengan pekerjaan yang mengirimnya: bila job melewati
  `timeout`-nya, atau request HTTP melewati timeout-nya dengan
  `HTTP_CANCEL_ON_TIMEOUT=enforce` ([Operasional](operations.md)), koneksinya
  ditutup dan panggilannya melempar `OperationCancelledException`, yang tidak
  diulang oleh `retry`. Pihak lain mungkin sudah menerimanya: kirim
  idempotency key bersama pembayaran, dan jalankan panggilan yang tidak boleh
  terputus di dalam `CancellationToken.uncancellable`.
- Jawaban gzip yang body-nya berakhir di tengah, karena server-nya mati atau
  sesuatu di jalan memotongnya, melempar `ConnectionException`. Di Laravel
  jawaban itu menjadi respons dengan body yang pendek: curl tidak menyadari
  bahwa body-nya terpotong. Klien buatan sendiri
  (`HttpClientFactory(clientFactory:)`) mendekompresi sendiri: di sana potongan
  itu tidak disadari, dan redirect yang halamannya berisi gzip rusak gagal.
- `retry(times, delay:, when:)` mencoba hingga `times` kali bila koneksi
  gagal atau respons 4xx/5xx, atau bila `when(response, error)`
  menghendakinya, lalu mengembalikan respons terakhir. `retry` di Laravel
  melempar `RequestException` begitu percobaannya habis (argumen `throw`,
  `true` secara default); di sini panggil `throwIfFailed()` pada responsnya
  untuk hasil yang sama. Koneksi yang tidak bisa dibuat, atau timeout,
  melempar `ConnectionException`, termasuk kegagalan TLS; pesannya
  menampilkan URL dengan password dan nilai parameter query dan fragment
  yang sensitif (`token`, `api_key`, `signature`, `key[]`,
  `#access_token=`, ...) disamarkan, masing-masing nilai sampai `&` atau
  `#` berikutnya. URL ter-percent-encode di dalam nilai atau path yang
  memuat rahasia seperti itu ditampilkan sebagai `***` seluruhnya
  (`?next=***`), begitu pula bagian rahasia pada URL webhook Slack atau
  Discord dan URL bot Telegram (`https://hooks.slack.com/***`). Request
  tetap menyimpan URL-nya untuk kode. Untuk pesan Anda sendiri,
  `redactUrl(url)` dan `redactUrlInText(text)` melakukan hal yang sama;
  `secretPaths: [...secretUrlPaths, 'chat.example.com/hooks/']`
  menambahkan alamat yang path-nya rahasia untuk panggilan itu.
  Seperti di Laravel, setiap respons gagal diulang secara default.
  `POST` atau `PATCH` yang koneksinya gagal setelah status dan semua header
  jawabannya datang tidak diulang: pihak lain mungkin sudah menjalankannya.
  `when:` Anda sendiri dapat menghendakinya. Yang gagal sebelum itu, termasuk
  timeout tanpa jawaban, dikirim lagi, walau mungkin juga sudah dijalankan:
  kedua `when:` di bawah tidak melakukannya.
  `backoff:` menggantikan jeda tetap (`Http.exponentialBackoff()`, atau
  `Http.backoffSequence([...])` untuk `retry(3, [100, 200])` di Laravel),
  `jitter:` (0 sampai 1) menyebar jeda, dan
  `when: Http.retryOnConnectionOr5xx` (error koneksi, 429, dan 5xx) atau
  `Http.retryOnConnectionOnly` membiarkan client error lainnya. Keduanya
  mengulang kegagalan koneksi setelah request mungkin terkirim hanya untuk
  method yang idempoten (`GET`, `HEAD`, `OPTIONS`, `TRACE`, `PUT`, `DELETE`;
  RFC 9110): mengirim `POST` atau `PATCH` lagi dapat menjalankannya dua kali.
  Jawaban 429 atau 5xx bukan kegagalan koneksi, sehingga
  `retryOnConnectionOr5xx` mengulangnya untuk setiap method; memilih predikat
  itu berarti memilih mengulang `POST` yang dijawab 5xx. `POST` yang sudah
  dijawab `303` tidak pernah dikirim lagi, juga bila `GET` setelahnya gagal:
  Anda menerima error atau respons itu.
  `honorRetryAfter: true` menunggu sesuai `Retry-After` dari respons `429`
  atau `503`, paling lama `maxRetryAfter` (10 detik):

  ```dart
  await Http.retry(
    3,
    backoff: Http.exponentialBackoff(),
    jitter: 0.2,
    when: Http.retryOnConnectionOr5xx,
    honorRetryAfter: true,
  ).get(url);
  ```
- Respons: `status`, `body`, `json([path, fallback])`, `jsonMap()`,
  `header(name)`, `successful` (2xx), `ok` (200), `redirect`, `clientError`,
  `serverError`, `failed`, `bodyBytes` (body apa adanya, untuk respons
  biner), serta `throwIfFailed` / `throwIfClientError` /
  `throwIfServerError`.

## Saat sebuah layanan mati
<!-- sha256:114a0d66174a -->

Saat sebuah API eksternal menggantung, setiap request Anda yang
memanggilnya menunggu sampai timeout habis. `breaker()` berhenti memanggil
layanan yang terus gagal, lalu mencobanya lagi nanti. Fitur ini mati kecuali
Anda memintanya, dan hanya ada di Daravel: HTTP client Laravel tidak punya
padanannya.

<!-- include: packages/daravel/test/docs/security_examples_test.dart#http-client-breaker -->
```dart
/// Every call to the gateway starts here, so that all share the settings.
PendingRequest gateway() => Http.baseUrl('https://api.example.com')
    .timeout(5.seconds)
    .breaker(
      service: 'payments',
      failures: 5,
      within: 1.minutes,
      coolDown: 30.seconds,
      maxConcurrent: 20,
    );

Future<Object?> chargeStatus(String id) async {
  try {
    final response = await gateway().get('/v1/charges/$id');
    return response.throwIfFailed().json('status');
  } on HttpBreakerException catch (error) {
    // Nothing was sent. Without this catch the client gets a 503.
    return {'status': 'unknown', 'retry_after': error.retryAfter.inSeconds};
  }
}
```
<!-- /include -->

- **Terbuka** bila paling sedikit `failures` panggilan (5) gagal dalam
  rentang `within` (1 menit, dihitung per sepersepuluh, jadi bisa 6 detik lebih) dan jumlah itu paling sedikit `share` (0.5,
  separuh) dari panggilan yang sudah selesai. Yang dihitung gagal adalah
  error koneksi, timeout, atau jawaban 5xx. 4xx tetap sebuah jawaban, dan
  error dari kode Anda sendiri, disk, atau lampiran bukan kesalahan layanan
  itu; timeout tetap dihitung meskipun penyebabnya disk atau lampiran yang
  lambat. Layanan yang sibuk dengan sedikit error tetap dipakai;
  `share: 0` membukanya berdasarkan jumlah saja.
- **Layanan yang mati** setelah satu menit yang sibuk tidak terus dipakai
  karena keberhasilan lamanya: `share` juga terpenuhi bila terpenuhi pada
  bagian terakhir rentang itu. Bila semua panggilan gagal, breaker
  terbuka begitu seperlima `within` (12 detik) berlalu sejak kegagalan
  pertama dan sudah ada `failures` panggilan yang gagal dalam rentang itu,
  atau lebih cepat. Satu pemanggil yang menunggu 30 detik untuk setiap
  panggilan tidak pernah mencapai lima dalam semenit: perpendek
  `timeout`-nya, atau naikkan `within`.
  Pada layanan yang
  menggantung, kegagalan pertama baru muncul saat panggilan pertama kena
  timeout, jadi buat `timeout` pendek juga untuk pemanggil yang sibuk.
- **Selama terbuka**, panggilan langsung melempar `HttpBreakerException`
  dan tidak ada yang dikirim. `service` menyebut nama layanannya dan
  `retryAfter` menyatakan berapa lama lagi sampai layanan itu dicoba
  kembali.
- **Setelah `coolDown`** (30 detik), panggilan berikutnya diteruskan
  sedangkan yang lain tetap gagal. Jawaban di bawah 500 menutup breaker;
  satu kegagalan lagi memulai `coolDown` dari awal. Panggilan itu adalah
  panggilan Anda sendiri, bisa saja sebuah `POST`, bukan health check.
- **`service`** adalah nama yang dipakai bersama oleh panggilan-panggilan,
  apa pun URL-nya. Tanpa nama, setiap host dan port dihitung sendiri.
  Atur sebuah layanan di satu fungsi seperti di atas: pengaturannya
  mengikuti tiap panggilan, kecuali `within`, yang hanya satu untuk semua
  panggilan ke layanan itu.
- **`maxConcurrent`** langsung menolak panggilan selama sebanyak itu
  panggilan ke layanan tersebut sedang berjalan (`isFull` bernilai true).
  Secara default tidak ada batas. Pasang batas untuk layanan yang bisa
  menggantung: breaker baru mengetahuinya saat panggilan pertama kena
  timeout, dan sebelum itu tidak ada hal lain yang membatasi berapa banyak
  yang menunggu.

`HttpBreakerException` adalah `ConnectionException`, sehingga kode yang
sudah punya jalan cadangan saat layanan tidak bisa dijangkau juga
memakainya di sini. Request yang tidak menangkapnya dijawab
`503 Service Unavailable` dengan `Retry-After`, dan body-nya tidak menyebut
nama layanan. `ConnectionException` dari panggilan yang benar-benar dikirim
tetap menjadi 500.

Dengan `retry`, setiap percobaan dihitung. Begitu breaker terbuka tidak ada
percobaan lagi, dan panggilan berakhir dengan jawaban atau error dari
percobaan terakhirnya sendiri. Panggilan yang ditolak sejak awal tidak
diulang. `sink` termasuk bagian dari panggilannya: unduhan yang terputus
adalah kegagalan. Untuk beberapa panggilan sekaligus (`Future.wait`),
masing-masing dihitung.

Setiap isolate menghitung sendiri: dengan 8 worker, masing-masing harus
melihat cukup kegagalan sendiri sebelum berhenti memanggil, dan masing-masing
mengirim panggilannya sendiri setelah `coolDown`. `maxConcurrent` juga
berlaku per isolate. Log berisi satu baris untuk setiap perubahan status dan
tidak satu pun untuk request yang berakhir dengan `HttpBreakerException`
(layanan yang penuh memberi peringatan paling banyak sekali semenit), dan `/metrics`
menampilkan `http_client_breaker_state{service,state}` dan
`http_client_breaker_refused_total{service,reason}`
([Operasional](operations.md)).

Panggilan yang terputus karena waktu request atau job-nya habis
(`HTTP_CANCEL_ON_TIMEOUT=enforce`, job yang melewati `timeout`-nya) dihitung
gagal bila sudah berjalan 10 detik. Yang lebih singkat tidak dihitung sebagai
gagal maupun berhasil, karena sisa waktunya mungkin tinggal sesaat; begitu
pula panggilan yang dibatalkan karena alasan lain. Dengan `observe` panggilan
itu berjalan sampai `timeout`-nya sendiri, dan hasilnya dihitung. Bila request
Anda punya waktu kurang dari 10 detik, beri panggilan itu `timeout` yang lebih
pendek daripada request-nya; bila tidak, layanan yang menggantung tidak pernah
membuka breaker.

Breaker bekerja dengan `Http.fake` seperti dengan jaringan, dan membaca
`Clock.now()`, sehingga tes membukanya dengan stub yang gagal dan melewati
`coolDown` dengan `travel`. `Http.factory.restore()` melupakan semua
layanan.

## Unggahan
<!-- sha256:ef47a5053d33 -->

`attach(name, contents)` mengirim request sebagai `multipart/form-data`,
seperti `Http::attach()` di Laravel. Isinya boleh `File`, byte, `String`,
atau `Stream<List<int>>`. Field `form:`, atau entri map `json:` (map atau
list bersarang sebagai JSON-nya), dikirim sebagai bagian teks sebelum
file:

```dart
await Http.withToken(token)
    .attach('document', File('storage/app/report.pdf'))
    .attach('thumbnail', pngBytes, filename: 'thumb.png')
    .post('https://api.example.com/v1/media', form: {'folder': 'reports'});
```

- Body dikirim secara streaming. File atau stream hanya dibaca secepat
  koneksi mengirimnya, jadi unggahan besar tidak ditahan di memori.
  `timeout` mencakup seluruh unggahan.
- `filename` default-nya nama file. `contentType` default-nya tipe dari
  ekstensi file (`application/octet-stream` bila tidak ada); bagian tanpa
  nama file tidak mendapat content type. `headers:` menambah header ke
  bagian itu, kecuali `Content-Disposition` dan `Content-Type`, yang diatur
  bagian itu sendiri (`ArgumentError`).
- Bila semua panjangnya diketahui (file, byte, teks, dan stream yang diberi
  `length:`), request punya `Content-Length` yang tepat. Bila tidak,
  request dikirim chunked. Stream yang memberi jumlah byte berbeda dari
  `length:`-nya melempar `StateError`.
- File yang tidak bisa dibaca melempar `FileSystemException`-nya sebelum
  terhubung. Error dari stream saat mengirim dilempar apa adanya, bukan
  sebagai `ConnectionException`.
- `retry` membaca file lagi di setiap percobaan. Stream hanya bisa dibaca
  sekali, jadi request dengan bagian stream hanya dikirim sekali.
- Hanya `"`, CR, dan LF di nama bagian atau nama file yang di-encode
  dengan persen, seperti yang dilakukan browser; selebihnya, misalnya
  `résumé.pdf`, dikirim sebagai UTF-8. Baris baru di nilai header
  melempar `ArgumentError`. `body:` mentah, atau nilai `json:` yang bukan
  map, tidak bisa dikirim bersama lampiran dan melempar `ArgumentError`.

## Unduhan
<!-- sha256:1748281cdbf1 -->

`sink(disk, path)` mengalirkan body response yang berhasil ke disk
`Storage`, seperti `sink()` di Laravel; `sinkToFile(file)` mengalirkannya
ke file. Body ditulis begitu tiba, jadi unduhan besar tidak pernah ditahan
di memori:

```dart
final response = await Http.withToken(token)
    .timeout(2.minutes)
    .maxResponseSize(200 * 1024 * 1024)
    .sink(Storage.disk('s3'), 'media/2026/11/abc.pdf')
    .get(url);
response.bytesWritten; // byte yang ditulis
response.header('content-type');
```

- `body` response kosong dan `bytesWritten` adalah ukuran yang ditulis.
- Setiap body 2xx ditulis, jadi `204` atau request `HEAD` menulis file
  kosong. Hanya body 2xx yang ditulis: response yang gagal dibaca seperti
  biasa dan tetap punya `body`, untuk `throwIfFailed` atau pesan error, dan
  file yang sudah ada di path itu tetap disimpan.
- `timeout` dan `maxResponseSize` mencakup unduhan. Naikkan
  `maxResponseSize` (default 32 MiB) atau beri `null` untuk file yang lebih
  besar. Bila salah satunya habis, koneksi ditutup dan tidak ada yang
  disimpan: `sinkToFile` menulis ke file sementara di samping target lalu
  mengganti namanya setelah selesai, dan disk local melakukan hal yang sama.
  Setelah seluruh body tiba, disk memakai waktu yang ia perlukan untuk
  menyelesaikannya.
- Error dari disk atau file, misalnya `FileSystemException`, dilempar apa
  adanya, bukan sebagai `ConnectionException`, dan koneksi ditutup.
- Dengan `retry`, hanya percobaan yang berhasil yang ditulis.

## Testing
<!-- sha256:2febc7047156 -->

`Http.fake` menjawab request tanpa jaringan dan merekamnya:

<!-- include: packages/daravel/test/docs/security_examples_test.dart#http-client-fake -->
```dart
final http = Http.fake({
  'api.example.com/v1/*': Http.response({'id': 'ch_1'}, 201),
  'hooks.example.com/*': Http.sequence([
    Http.response({'error': 'busy'}, 503),
    Http.response({'ok': true}),
  ]),
  'slow.example.com/*': (ClientRequest request) => Http.response('ok'),
});
Http.preventStrayRequests(); // unstubbed URLs throw instead of answering 200

await createCharge('sk_test'); // the code under test

http.assertSent(
  (request) =>
      request.url.host == 'api.example.com' && request.json('amount') == 5000,
);
http.assertSentCount(1);
http.assertNotSent((request) => request.method == 'DELETE');
```
<!-- /include -->

Pola dicocokkan seperti di Laravel: `*` adalah wildcard dan scheme boleh
tidak ditulis, jadi `example.com/*` juga cocok dengan
`https://shop.example.com/x`. Tanpa stub, setiap request menjawab 200
kosong.

`Http.fake` membaca setiap bagian request multipart ke `request.parts`
(`ClientPart`: `name`, `filename`, `contentType`, `bytes`, `text`).
`request.hasFile(name, contents:, filename:)` bekerja seperti `hasFile`
di Laravel: semua bagian diperiksa, jadi field teks dengan nama itu juga dihitung
kecuali `filename:` diberikan. `request.data()` memberi nilai setiap field teks,
dan setiap file sebagai `ClientPart`-nya:

```dart
http.assertSent(
  (request) =>
      request.hasFile('document', filename: 'report.pdf') &&
      request.data()['folder'] == 'reports',
);
```

Body stub ditulis ke sink milik request yang memakainya.
`Http.response(stream)` menjawab dengan `Stream<List<int>>`, dibaca sekali,
untuk menguji unduhan per potongan; kembalikan dari fungsi agar bisa
menjawab lebih dari satu request:

```dart
Http.fake({
  'cdn.example.com/*': (ClientRequest request) =>
      Http.response(File('test/fixtures/report.pdf').openRead()),
});
```
