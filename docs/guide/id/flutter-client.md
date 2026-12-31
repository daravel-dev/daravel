<!-- source: flutter-client.md -->
<!-- sha256:fa59c5dbfcf6 -->
# Client Flutter

`dartisan client:flutter` menghasilkan paket client Dart bertipe dari route
Anda. Paketnya Dart biasa di atas `package:http`, jadi bisa dipakai di
aplikasi Flutter (mobile dan desktop) dan di tool command-line Dart. Karena
server dan aplikasinya memakai bahasa yang sama, client dibangun dari tabel
route dan rule validasi milik server sendiri, bukan dari spesifikasi yang
ditulis tangan, dan Anda tidak perlu `build_runner`.

```bash
dart run bin/dartisan.dart client:flutter --output=../mobile/packages/app_client
```

| Opsi | Default | Artinya |
| :-- | :-- | :-- |
| `--output` | `../app_client` | Direktori paket, relatif terhadap aplikasi |
| `--package-name` | `app_client` | Nama paket, sekaligus nama kelas client (`AppClient`) |
| `--prefix` | `/api` | Hanya route di bawah path ini (`/` untuk semua) |
| `--base-url` | `APP_URL` | Base URL default milik client |
| `--locale` | `APP_LOCALE` | Bahasa pesan validasi |
| `--state` | tidak ada | Adapter state: `riverpod`, `bloc`, `cubit` (dipisah koma) |
| `--watch` | | Bangkitkan ulang saat route, request, resource, atau `.env` berubah |

Tambahkan ke aplikasi Flutter dengan path dependency (`app_client: {path:
packages/app_client}`) dan jalankan lagi command-nya setiap kali route
berubah. File yang dihasilkan akan ditimpa. `pubspec.yaml` dan
`analysis_options.yaml` hanya ditulis sekali, jadi Anda bisa menambahkan
isinya.

## Apa berasal dari mana
<!-- sha256:c949c2cd76b9 -->

Command ini mem-boot aplikasi seperti `openapi:generate` dan membaca
metadata setiap route
([Routing](routing.md#validasi-dan-respons-yang-dideklarasikan)). Proyek
baru (`dartisan new`) sudah mendeklarasikannya untuk route auth, jadi
`api.auth.register(...)`, `login(...)`, `me()`, dan `logout()` sudah
bertipe sejak awal:

| Di route | Di client |
| :-- | :-- |
| `.name('users.store')` | `api.users.store(...)`; nama satu segmen seperti `ping` menjadi method di client itu sendiri |
| `{id}` dengan `.whereNumber('id')` | `int id` posisional (parameter lain bertipe `String`) |
| `.validates(FormRequest)` / `.rules({...})` | parameter bernama yang tipenya dari rule, ditambah kelas input dengan rule yang dicek di perangkat |
| `.returns(schema, name: 'User')` | model `User` dengan `fromJson` dan `toJson`; string date-time menjadi `DateTime` |
| `shape: .paginated` / `.simplePaginated` / `.cursorPaginated` | `ApiPage<User>`, `SimplePage<User>`, `CursorPage<User>` dan parameter `page` atau `cursor` |
| `shape: .collection` | `List<User>` |
| `raw: true` di samping sebuah shape | tipe yang sama; list yang dikembalikan tanpa resource membutuhkannya, paginator juga dibaca tanpa itu |
| `'title': 'User'` di sebuah schema | nama model: schema yang dipakai ulang di respons lain (`user` di respons token) adalah kelas `User` yang sama; objek lain dengan judul itu menjadi `User2` bila keduanya berbeda di Dart: pada sebuah field, tipenya, atau boleh tidaknya `null` (bukan pada `description` atau `maxLength`, juga bukan pada `format` yang tidak mengubah tipenya), dan sebuah catatan menyebutkannya |
| `oneOf: [User, {'type': 'null'}]` (atau `anyOf`), `'type': ['object', 'null']` | field `User?` yang nullable; sebagai `items` sebuah list `List<User?>`, sebagai seluruh jawaban `Future<User?>` |
| `{r'$ref': '#/components/schemas/User'}` | model yang didaftarkan `.returns(..., name: 'User')`, atau kalau tidak ada, yang pertama dengan `'title': 'User'`; `Object?` bila keduanya tidak ada, dan sebuah catatan menyebutkannya |
| `.returns(const {}, status: 204)` | `Future<void>` |
| `.returnsFile(contentType: ...)` | `Future<ApiFile>`: byte, nama file dari `Content-Disposition` (`filename*` didahulukan), dan content type |
| rule `file` | parameter `http.MultipartFile`, dikirim sebagai `multipart/form-data` |
| `router.ws(...)` | method yang mengembalikan URL `ws://` / `wss://` |
| tanpa metadata | `Future<Object?>` dengan map `body` atau `query` |

```dart
final api = AppClient(baseUrl: 'https://api.example.com');

final user = await api.users.store(
  name: 'Teo',
  email: 'teo@example.com',
  password: 'Secret123',
  passwordConfirmation: 'Secret123',
);

final ApiPage<User> page = await api.users.index(page: 2);
print('${page.items.length} of ${page.total}');
```

## Error
<!-- sha256:4d9c5edf8813 -->

Body error dari Laravel menjadi exception:

| Status | Exception | Field yang berguna |
| :-- | :-- | :-- |
| 422 | `ValidationException` | `errors` per field, `first('email')` |
| 401 | `UnauthenticatedException` | |
| 429 | `TooManyRequestsException` | `retryAfter` |
| 4xx/5xx lainnya | `ApiException` | `status`, `message`, `body` |

```dart
try {
  await api.users.store(...);
} on ValidationException catch (e) {
  setState(() => emailError = e.first('email'));
}
```

## Percobaan ulang yang aman
<!-- sha256:e68740a5fb34 -->

Ponsel sering kehilangan koneksi, dan sering kali setelah server
menyelesaikan pekerjaannya. Karena itu operasi tulis ke route dengan
[`.idempotent()`](routing.md#percobaan-ulang-yang-aman) dikirim ulang oleh
client, dengan satu `Idempotency-Key` acak untuk semua percobaan dalam satu
pemanggilan, sehingga server menjalankannya satu kali:

```dart
final order = await api.orders.store(productId: 7); // sampai 6 percobaan, 1 pesanan
```

Request dikirim ulang setelah koneksi terputus, tidak ada jawaban dalam 60
detik, `502`, `503`, atau `504`, dan `409` dengan `Retry-After` (percobaan
pertama masih berjalan di server). Jedanya berlipat dua dari setengah detik
sampai paling lama 30 detik, sebagian acak, dan tidak pernah lebih pendek
dari `Retry-After`. Setelah percobaan terakhir, error-nya dilempar. Kegagalan
yang diulang oleh server (`Idempotency-Replayed`) langsung mengakhiri
percobaan: handler sudah berjalan dan gagal, dan key ini tidak akan mendapat
jawaban lain. Percobaan
yang kehabisan waktu diminta batal sebelum percobaan berikutnya mulai, dan
HTTP client bawaan lalu menghentikan upload-nya. `httpClient:` milik Anda
sendiri yang tidak bisa membatalkan request tidak mendapat percobaan lagi
begitu ia mulai membaca body sebagai stream. Client yang mengambil seluruh
body sekaligus tidak bisa dikenali: ia mungkin masih meng-upload percobaan
lama bersamaan dengan yang berikutnya, dan server hanya menjalankan salah
satunya karena key-nya sama.

Operasi tulis ke route tanpa opsi ini tidak pernah dikirim ulang: client tidak
bisa tahu apakah pekerjaannya sudah dilakukan. `GET` aman diulang, tetapi
client hanya melakukannya bila Anda minta, agar layar tanpa jaringan
langsung memberi tahu:

```dart
final api = AppClient(
  retry: const RetryPolicy(
    retries: 3,
    delay: Duration(milliseconds: 250),
    maxDelay: Duration(seconds: 10),
    timeout: Duration(seconds: 20),
    reads: true, // GET juga
    maxBytes: 32 * 1024 * 1024, // form berisi file, default 16 MiB
  ),
);
```

`timeout` berlaku untuk satu percobaan utuh, termasuk upload: naikkan untuk
file besar. Form berisi file ditampung di memori agar bisa dikirim ulang,
karena `package:http` hanya memberikan isi sebuah file satu kali. Di atas
`maxBytes` (16 MiB bila tidak Anda atur) form dibaca langsung dari file-nya
selama dikirim: satu kali, tanpa percobaan ulang dan tanpa `timeout`.
`RetryPolicy.none` mematikan percobaan ulang, untuk seluruh client
atau, sebagai `retry:`, untuk satu pemanggilan.

Saat semua percobaan gagal, pesanannya bisa saja sudah ada. Untuk
mengirimnya nanti tanpa membuat pesanan kedua, buat sendiri key-nya dan
simpan bersama pesanannya, seperti yang dilakukan antrean offline:

```dart
final key = newIdempotencyKey(); // disimpan bersama pesanan, sebelum dikirim
await api.orders.store(productId: 7, idempotencyKey: key);
```

Server mengingat sebuah key selama 24 jam, kecuali route menentukan lain, dan
hanya di [store yang menyimpannya selama itu](routing.md#percobaan-ulang-yang-aman):
`database` atau `redis`, bukan `process` yang menjadi default. Antrean yang
mengirim berjam-jam kemudian membutuhkan salah satunya.

Pertahankan key-nya selama hasilnya belum pasti: setelah koneksi terputus,
timeout, atau `ApiException` yang `replayed`-nya false. Bila `replayed`
bernilai true, itulah jawaban akhir untuk key tersebut. Pesanannya sempat
diproses lalu gagal, dan mungkin sudah tersimpan sebagian. Pada `409`
jawabannya tidak ada lagi: pesanannya kemungkinan besar sudah selesai, tetapi
server tidak bisa memastikannya. Jadi jangan
mengirimnya lagi dengan key yang sama (hasilnya tidak berubah), dan jangan
pula otomatis dengan key baru (bisa menjadi pesanan kedua). Tampilkan kepada
user agar ia memeriksa apakah pesanannya ada; ketukan berikutnya adalah
pemanggilan baru dengan key baru:

```dart
try {
  await api.orders.store(productId: 7, idempotencyKey: key);
} on ApiException catch (error) {
  if (error.replayed) {
    // Keluarkan dari antrean: "Pesanan ini mungkin tidak berhasil. Periksa dulu."
  }
}
```

Kirim nilai yang sama setiap kali: nilai lain dengan key yang sama menjadi
`422`, yang dilempar sebagai `ValidationException` tanpa error per field.

## Validasi di perangkat
<!-- sha256:e6ae4ac44655 -->

Setiap kelas input menyimpan rule server sebagai `static const rules`,
method `validate()` yang mengembalikan pesan per field, dan satu fungsi
`validate<Field>` per field yang cocok untuk `TextFormField.validator`:

```dart
TextFormField(
  decoration: const InputDecoration(labelText: 'Email'),
  validator: UsersStoreInput.validateEmail,
);
```

Pesannya tidak diterjemahkan dua kali. Pesan itu sudah di-resolve oleh
translator server saat client dihasilkan, dengan `attributes()` dan
`messages()` milik form request, jadi bunyinya persis seperti 422 yang akan
dikirim server. Semantik rule-nya juga disalin dari server. Semantik itu
mencakup nilai kosong, `nullable`, `sometimes`, dan `bail`, dan `min`/`max`
memilih pesan string, numerik, array, atau file berdasarkan tipe nilainya,
seperti di server. Field file diperiksa pada `http.MultipartFile`-nya, dan
rule ukurannya dihitung dalam kilobyte. Test generator menjalankan keduanya
pada input yang sama dan mengharapkan pesan yang sama.

Rule yang butuh server, seperti `unique`, `exists`, tanggal, tipe file,
closure, dan rule wildcard (`tags.*`), tidak disertakan. Begitu juga semua
rule milik field yang bisa diabaikan oleh rule `exclude`, beserta field di
bawahnya. Kelas input mencantumkannya ("Checked by the server only"), begitu pula output
command-nya. Server tetap menjadi penentu: client yang lolos tetap bisa
mendapat 422 bila, misalnya, email-nya sudah dipakai.

Field yang null tidak dikirim, kecuali yang memakai `present|nullable`: server
menolak request tanpa key-nya. Di query dan di samping file, yang tidak
mengenal null, field itu dikirim sebagai teks kosong. List atau map ditulis di
sana seperti `http_build_query` dari PHP, `ids[0]=1&ids[1]=2`, dan boolean
sebagai `1` atau `0`. List kosong tidak dikirim di sana, jadi bagi server field
itu tidak diberikan: di samping file, sampaikan lewat field lain bahwa sebuah
list dikosongkan. Di dalam sebuah list, list kosong yang masih diikuti item lain
tiba sebagai null, karena item yang lain tetap di tempatnya.

`confirmed` membandingkan dua field, jadi validator satu field melewatinya
kecuali Anda memberikan nilai lainnya: `validatePassword(value,
{'password_confirmation': confirmController.text})`. `validate()` pada
seluruh input menyertakannya.

## Token
<!-- sha256:670e4d74cef3 -->

Request mengirim `Authorization: Bearer <token>` bila `TokenStore` milik
client menyimpan token. `MemoryTokenStore` default melupakan token saat
aplikasi di-restart. Implementasikan `TokenStore` di atas
`flutter_secure_storage` untuk menyimpannya:

```dart
final class SecureTokens implements TokenStore {
  const SecureTokens(this.storage);
  final FlutterSecureStorage storage;
  @override
  Future<String?> read() => storage.read(key: 'token');
  @override
  Future<void> write(String? token) => token == null
      ? storage.delete(key: 'token')
      : storage.write(key: 'token', value: token);
}

final api = AppClient(tokens: SecureTokens(const FlutterSecureStorage()));
final login = await api.auth.login(email: email, password: password);
await api.tokens.write(login.token);
final me = await api.auth.me(); // dikirim dengan token
```

## Server-sent events dan WebSocket
<!-- sha256:ba085dd72aae -->

`events(path)` membaca stream `Response.sse` sebagai `SseMessage` (`event`,
`data`, `id`, `json`). Stream berakhir pada event `</stream>` dari server:

```dart
await for (final message in api.events('/api/orders/7/status')) {
  print(message.json);
}
```

Route WebSocket menjadi method yang mengembalikan URL-nya. Hubungkan dengan
header milik client agar middleware `auth` di route melihat token-nya:

```dart
final socket = await WebSocket.connect(
  api.socketRoomsByRoom('lobby').toString(),
  headers: await api.requestHeaders(),
);
```

Di Flutter web, browser tidak bisa memasang header WebSocket dan
`package:http` mem-buffer respons yang di-stream, jadi pakai keduanya di
mobile dan desktop.

## Manajemen state
<!-- sha256:afcb530b2512 -->

`--state` menambahkan adapter di atas client. Adapter memakai paket
`riverpod` dan `bloc` yang Dart murni, yang menjadi dasar `flutter_riverpod`
dan `flutter_bloc`, jadi `ProviderScope`, `BlocProvider`, dan `BlocBuilder`
bekerja dengannya seperti biasa. Command ini menambahkan dependency ke
`pubspec.yaml` paket baru. Untuk paket yang sudah ada, command ini mencetak baris
yang perlu ditambahkan.

```bash
dart run bin/dartisan.dart client:flutter --state=riverpod,cubit
```

**Riverpod** (`providers.dart`). Ada satu provider untuk client dan satu
`FutureProvider.autoDispose` untuk setiap route `GET` yang mengembalikan
data. Route dengan parameter menjadi family. Dengan beberapa parameter,
argumennya berupa record, yang dibandingkan berdasarkan nilai, sehingga
setiap build mendapat request ter-cache yang sama:

```dart
ProviderScope(
  overrides: [
    appClientProvider.overrideWithValue(
      AppClient(
        baseUrl: 'https://api.example.com',
        tokens: SecureTokens(storage),
      ),
    ),
  ],
  child: const App(),
);

final user = ref.watch(usersShowProvider(7)); // AsyncValue<User>
final page = ref.watch(usersIndexProvider(2)); // AsyncValue<ApiPage<User>>
ref.invalidate(usersShowProvider); // ambil ulang
```

Operasi tulis tidak punya provider. Panggil client dari sebuah handler:
`ref.read(appClientProvider).auth.login(...)`.

**Cubit** (`cubits.dart`) dan **Bloc** (`blocs.dart`). Ada satu per route:
`load(...)` untuk `GET` dan `submit(...)` untuk operasi tulis, atau event
seperti `UsersShowRequested(7)` untuk Bloc. State-nya berupa
`RemoteState<T>`:

| State | Artinya |
| :-- | :-- |
| `RemoteIdle` | belum ada yang diminta |
| `RemoteLoading` | sedang berjalan; `previous` menyimpan data terakhir selama memuat ulang |
| `RemoteData` | `data` |
| `RemoteError` | `error`; `validation` adalah `ValidationException` dari sebuah 422 |

```dart
BlocProvider(
  create: (_) => AuthLoginCubit(api),
  child: BlocBuilder<AuthLoginCubit, RemoteState<AuthToken>>(
    builder: (context, state) => switch (state) {
      RemoteLoading() => const CircularProgressIndicator(),
      RemoteError(:final validation) => Text(
        validation?.first('email') ?? 'Failed',
      ),
      _ => LoginForm(
        onSubmit: (email, password) => context.read<AuthLoginCubit>().submit(
          email: email,
          password: password,
        ),
      ),
    },
  ),
);
```

Map `body`/`query` tanpa tipe tidak disertakan di adapter, karena map baru
di setiap build tidak akan pernah dianggap sama. Route yang mendeklarasikan
input-nya mendapat semua field; berikan objek map atau list yang sama ke
sebuah provider di setiap build, kalau tidak ia mengambil data lagi tiap kali,
dan objek baru bila isinya berubah: map yang diubah di tempat tetap dianggap
sama.

## Mode watch
<!-- sha256:fa9625c58b41 -->

`--watch` membangkitkan ulang paket setiap kali file di bawah `lib`,
`routes`, `bootstrap`, atau `config` berubah, atau `.env` berubah. Tabel
route dikompilasi ke dalam program yang berjalan, jadi setiap run adalah
proses `client:flutter` yang baru. Perubahan yang disimpan selama sebuah run
memulai run berikutnya. Paket yang dihasilkan sendiri diabaikan bila berada
di dalam proyek. Biarkan berjalan di samping `dartisan serve --watch`:

```bash
dart run bin/dartisan.dart client:flutter --output=../mobile/packages/app_client --state=riverpod --watch
```

## Aplikasi versi lama
<!-- sha256:8427ce0130d3 -->

Orang bisa berbulan-bulan memakai versi lama sebuah aplikasi mobile. Sebelum
rilis, `dartisan api:breaking` membandingkan API yang sekarang dengan API
yang menjadi dasar client lama, lalu menyebutkan setiap perubahan yang
merusak client itu:

```bash
dart run bin/dartisan.dart api:breaking --against=v1.2.0
```

```text
BREAKING GET /api/users/{id} (UserController@show): response 200: field "data.email" removed
WARNING POST /api/orders (OrderController@store): response 201: field "data.status" new value "held"
1 breaking, 1 warning, 0 unknown (against openapi.json committed at v1.2.0, 3f32102)
5 responses declare no body, 2 requests declare no rules; a change there is not seen
```

| Temuan | Artinya | Contoh |
| :-- | :-- | :-- |
| `BREAKING` | Client lama gagal, atau kehilangan sesuatu yang dibacanya | route dihapus; field wajib baru; rule lebih ketat ([yang terlihat](#yang-tidak-terlihat)); kini harus login; field response dihapus, berganti tipe, atau kini bisa null |
| `WARNING` | Client hasil generate tetap jalan, tetapi aplikasi di sekitarnya mungkin tidak menduganya | nilai enum baru; `200` menjadi `201` dengan body yang masih terbaca client lama; field request yang kini diabaikan |
| `UNKNOWN` | Kedua versi berbeda dan dokumennya tidak cukup untuk menilai | response yang tidak lagi punya `.returns(...)`; `pattern` yang berubah |

Tambahan yang opsional bukan temuan, begitu juga perubahan dokumentasi.

| Opsi | Artinya |
| :-- | :-- |
| `--against` | Ref git (tag, branch, commit) atau dokumen OpenAPI 3 dalam JSON, relatif terhadap proyek |
| `--allow` | File berisi temuan yang diterima |
| `--strict` | `WARNING` atau `UNKNOWN` juga membuatnya gagal |
| `--json` | Hasil dalam JSON, beserta daftar body yang tidak dideklarasikan (`unseen`) |

Exit code-nya `0` bila tidak ada yang rusak, `1` bila ada (hanya `BREAKING`
yang dihitung, kecuali dengan `--strict`), dan `2` bila tidak bisa
membandingkan.

Untuk ref git, command ini membaca `openapi.json` yang di-commit di sana.
Proyek baru tidak menyimpan file itu di git, jadi biasanya tidak ada. Bila
begitu, command ini melakukan checkout ref tersebut di git worktree
sementara, menjalankan `dart pub get` dan `openapi:generate` milik versi itu
dengan salinan file `.env` Anda yang sekarang, lalu menghapus worktree
beserta salinannya, juga setelah error atau Ctrl-C. Baris-baris terakhir
menyebutkan mana dari keduanya yang dipakai. Aplikasi lama itu boot dengan
pengaturan Anda yang sekarang, jadi database-nya adalah yang ada di `.env`
Anda. Bila gagal boot, keluarannya tidak ditampilkan karena bisa memuat
nilai dari `.env`. Setiap langkah diberi waktu sepuluh menit; yang menunggu
lebih lama dihentikan, dengan exit code 2. Untuk menghemat waktunya, hapus `openapi.json` dari
`.gitignore` dan commit file itu di setiap rilis.

Berikan hanya ref yang Anda percaya. `dart pub get` dan aplikasi dari ref itu
berjalan dengan hak akses Anda dan bisa membaca salinan file `.env` Anda:
jangan pernah menyebut branch dari pull request orang asing di CI. Bila
worktree-nya tidak bisa dihapus, command ini mencetak path-nya agar Anda hapus
sendiri; tidak ada yang menghapusnya bila command itu sendiri dimatikan paksa,
misalnya dengan `SIGKILL`.

### Menerima sebuah perubahan
<!-- sha256:82d63c9b88e1 -->

Temuan yang Anda terima ditulis ke sebuah file, persis seperti yang dicetak,
di bawah baris `#` yang berisi alasannya. Alasan itu berlaku untuk
baris-baris di bawahnya sampai baris kosong berikutnya; temuan tanpa alasan
ditolak:

```text
# No app since 3.1 shows the address, and 3.0 is refused at the start.
BREAKING GET /api/users/{id} (UserController@show): response 200: field "data.email" removed
```

```bash
dart run bin/dartisan.dart api:breaking --against=v1.2.0 --allow=api-accepted.txt
```

### Di CI
<!-- sha256:40542b757494 -->

Bandingkan dengan rilis yang menjadi dasar aplikasi tertua yang masih
dipakai. Sebutkan rilis itu sendiri, jangan pernah ref yang dibawa sebuah pull
request: kodenya akan berjalan dengan `.env` milik job tersebut.
`actions/checkout` hanya mengambil satu commit, jadi langkah ini
mengambil tag-nya dulu:

```yaml
- run: cp .env.example .env
- name: Changes that break installed apps
  run: |
    git fetch --depth=1 origin tag v1.2.0
    dart run bin/dartisan.dart api:breaking --against=v1.2.0 --allow=api-accepted.txt
```

### Yang tidak terlihat
<!-- sha256:a2054fec354e -->

Command ini membandingkan dua dokumen OpenAPI, jadi ia diam soal hal yang
tidak ada di dalamnya. Untuk hal-hal berikut, tidak ada temuan bukan berarti
aman:

- **Guard.** `auth` dan `auth:<guard>` didokumentasikan sama: route yang
  pindah ke guard lain bukan temuan. Begitu juga middleware yang tidak
  dikenali dari aliasnya.
- **Sebagian besar rule.** Yang tercatat di dokumen adalah tipe, `required`,
  `present`, `accepted`, `declined`, `sometimes`, `nullable`, `confirmed`,
  `in` dan enum, `regex`, `digits` dan `digits_between` (ditambahkan:
  `BREAKING`, diubah: `UNKNOWN`), format dari `email`, `url`, `uuid`, `date`,
  dan password, apakah sebuah field berupa file, serta `min`, `max`,
  `between`, dan `size` pada string, angka, list, atau file (untuk file:
  `UNKNOWN`). Rule lain yang ditambahkan atau diperketat tidak menjadi
  temuan: `prohibited`, perbandingan (`after`, `gt`, `same`), `starts_with`,
  `not_in`, tipe yang diizinkan `mimes`, `exists`, `unique`, closure, dan
  rule buatan Anda sendiri yang tidak punya `schemaHint`.
- **Syarat.** Field yang hanya dibutuhkan sebagian request (`required_if`,
  `required_with`, `exclude_unless:kind,company|required`, `Rules.when`)
  bersifat opsional di dokumen. Description-nya menyebutkan syaratnya, tetapi
  description tidak dibandingkan, kecuali milik file (`UNKNOWN`): field baru
  seperti itu tidak menjadi temuan, meskipun server menolak client lama yang
  memenuhi syaratnya.
- **Route WebSocket.** Route ini tidak ada di dokumen, jadi yang dihapus atau
  berubah tidak menjadi temuan.
- **Validasi di dalam handler.** `request.validate(...)` tidak ada di
  dokumen; `.validates(...)` dan `.rules(...)` ada.
- **Body yang tidak dideklarasikan.** Response tanpa `.returns(...)` dan
  request tanpa rule. Baris terakhir menghitungnya, dan `--json` menyebutkan
  daftarnya.
- **Perilaku.** Field yang sama dengan arti, urutan, atau satuan yang
  berbeda.

Dokumen dari Daravel yang lebih lama, baik yang di-commit maupun yang
dibangkitkan dari ref lama, juga bisa berbeda karena `openapi:generate`
sendiri kini mencatat lebih banyak hal. Sebelum 1.31, `address` disebut
opsional padahal `address.city` wajib, `required|nullable` disebut membolehkan
null, dan `present`, `accepted`, `declined`, serta `digits` belum dikenal.
Bila dibandingkan dengan versi seperti itu, semuanya muncul sebagai
`BREAKING`, meskipun server memang selalu menolak request tersebut. Terima
temuan itu dengan alasan ini.
