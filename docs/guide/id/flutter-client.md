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
<!-- sha256:30d22ae799f2 -->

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
| `'title': 'User'` di sebuah schema | nama model: schema yang dipakai ulang di respons lain (`user` di respons token) adalah kelas `User` yang sama |
| `oneOf: [User, {'type': 'null'}]` (atau `anyOf`), `'type': ['object', 'null']` | field `User?` yang nullable |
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
<!-- sha256:eb3ba155959a -->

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
dari `Retry-After`. Setelah percobaan terakhir, error-nya dilempar. Percobaan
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
Kirim nilai yang sama setiap kali: nilai lain dengan key yang sama menjadi
`422`, yang dilempar sebagai `ValidationException` tanpa error per field.

## Validasi di perangkat
<!-- sha256:9aaccb272f0a -->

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
closure, dan rule wildcard (`tags.*`), tidak disertakan. Kelas input
mencantumkannya ("Checked by the server only"), begitu pula output
command-nya. Server tetap menjadi penentu: client yang lolos tetap bisa
mendapat 422 bila, misalnya, email-nya sudah dipakai.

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
<!-- sha256:9179a4748a70 -->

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
input-nya mendapat semua field.

## Mode watch
<!-- sha256:37266a7571f6 -->

`--watch` membangkitkan ulang paket setiap kali file di bawah `lib`,
`routes`, `bootstrap`, atau `config` berubah, atau `.env` berubah. Tabel
route dikompilasi ke dalam program yang berjalan, jadi setiap run adalah
proses `client:flutter` yang baru. Perubahan yang disimpan selama sebuah run
memulai run berikutnya. Paket yang dihasilkan sendiri diabaikan bila berada
di dalam proyek. Biarkan berjalan di samping `dartisan serve --watch`:

```bash
dart run bin/dartisan.dart client:flutter --output=../mobile/packages/app_client --state=riverpod --watch
```
