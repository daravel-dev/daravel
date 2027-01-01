<!-- source: validation.md -->
<!-- sha256:e88870848614 -->
# Validasi

Validasi request secara inline dengan string rule Laravel, atau dengan rule
bertipe dari `Rules`, yang bisa dirangkai:

```dart
final data = await request.validate({
  'email': 'required|email|unique:users',
  'password': 'required|min:8|confirmed',
  'role': Rules.required().inList(['admin', 'editor']),
  'tags.*': 'string|max:20',
});
data.string('email'); // akses bertipe, hanya ke input yang sudah divalidasi
```

`integer`, `number`, `decimal`, `boolean`, dan `dateTime` mengonversi apa yang
dikirim: `'42'` dari sebuah form menjadi `42`, dan `data.list<int>('ids')`
melakukannya untuk setiap item. Nilai yang tidak punya bentuk itu menjadi
`StateError`, jadi rule-nya harus menjaminnya (`integer`, `ids.*`). `string`
adalah teks dari nilai apa pun, `'10'` untuk sebuah angka.

Dengan rangkaian, compiler mengecek nama rule dan argumennya:

```dart
router.post('/users', users.store).rules({
  'email': Rules.required().string().email().max(255).unique('users'),
  'age': Rules.nullable().integer().min(18),
  'avatar': Rules.nullable().image().max(2048),
});
```

Setiap `Rules.x()` memulai rangkaian, setiap langkah menambahkan rule dengan
nama yang sama, dan rangkaian memvalidasi, melaporkan, serta
mendokumentasikan (OpenAPI) persis seperti string padanannya. String, objek
rule, dan rangkaian bisa dicampur bebas dalam satu list.

String rule di-parse saat sebuah request divalidasi, seperti di Laravel. Karena
itu salah ketik tidak ketahuan saat boot: setiap request yang sampai ke rule itu
dijawab 500, di test maupun di produksi. `dartisan lint`
(`invalid_validation_rule`) melaporkannya sebelum itu beserta barisnya, termasuk argumen yang hilang seperti `max` tanpa nilai. Keduanya menyarankan
rule terdekat: `Unknown validation rule "emial" (did you mean "email"?)`.

Kegagalan melempar `ValidationException`, yang dirender sebagai body 422
dari Laravel:

```json
{
  "message": "The email field is required. (and 1 more error)",
  "errors": {
    "email": ["The email field is required."],
    "password": ["The password field must be at least 8 characters."]
  }
}
```

Pesan bahasa Inggris bawaan identik dengan `lang/en/validation.php` Laravel 13
(dicek suite konformansi terhadap file aslinya). Bahasa Indonesia tersedia
sebagai locale kedua: set `request.attributes['locale'] = 'id'` (misalnya di
sebuah middleware).

### Nama field dalam pesan
<!-- sha256:bef94db0e869 -->

Sebuah pesan menampilkan nama pertama yang ditemukan untuk field-nya:

1. argumen `attributes:` pada `request.validate` (atau `attributes()` pada
   sebuah `FormRequest`);
2. baris terjemahan `validation.attributes.<field>`, yaitu array `attributes`
   pada `lang/<locale>/validation.php` di Laravel, dalam locale request lalu
   dalam locale fallback;
3. field itu sendiri, dengan `_` ditampilkan sebagai spasi.

```dart
.withTranslations({
  'en': {
    'validation': {
      'attributes': {'email': 'email address', 'items.*.price': 'price'},
    },
  },
  'id': {
    'validation': {
      'attributes': {'email': 'alamat email', 'items.*.price': 'harga'},
    },
  },
})
```

Untuk field dari rule ber-wildcard, keduanya membaca entri pada key item-nya
(`items.0.price`) dan, bila tidak ada, entri pada key rule-nya
(`items.*.price`), kecuali bila key item-nya memuat titik: Laravel mencocokkan
`*` pada key rule dengan teks tanpa titik, sehingga `items.*.price` tidak
menamai `items.a.b.price`. Nama yang kosong atau `'0'` dianggap tidak
diberikan, seperti di Laravel. Field lain yang disebut sebuah rule (`:other`
pada `same`, `:values` pada `required_with`, `:date` pada `after`) ditampilkan
dengan cara yang sama. Lihat [Lokalisasi](localization.md) untuk cara
mendaftarkan baris.

Urutannya sama dengan Laravel, diukur baris demi baris di Laravel 13.44.1
(12.74.0 memberi jawaban yang sama). Hal-hal berikut berbeda:

- Key yang memuat `*` hanya dihitung bila key itu adalah key rule-nya
  sendiri. Laravel mencocokkan setiap key semacam itu dengan field-nya.
- Baris yang tidak ada dalam locale request diambil dari locale fallback.
  Laravel membaca seluruh array `attributes` dari satu locale.
- Field itu sendiri ditampilkan seperti tertulis, dengan setiap `_` sebagai
  spasi: `firstName` tetap `firstName` (Laravel: `first name`), dan
  `items.0.first_name` dari rule ber-wildcard menjadi `items.0.first name`
  (Laravel menampilkannya seperti tertulis).
- Baris yang bukan string ditampilkan sebagai teksnya: list sebagai
  `[a, b]`, `true` sebagai `true`. Laravel menampilkan `true` sebagai `1`
  dan menganggap list, `false`, atau nol sebagai tidak ada nama.
- Baris JSON (`lang/<locale>.json`) dengan key
  `validation.attributes.<field>` juga memberi nama field-nya. Laravel hanya
  membaca baris ber-key.

Klien Flutter yang dibangkitkan `dartisan client:flutter` memeriksa input
dengan nama yang dipakai saat klien itu dibangkitkan: klien tidak membaca
baris-baris ini, sehingga pesannya bisa menyebut sebuah field dengan nama
yang berbeda dari pesan server.

## Semantik yang dikunci ke Laravel
<!-- sha256:411108fc4574 -->

- `nullable` menghentikan rule berikutnya bila nilainya `null`.
- Field yang tidak ada dan tidak `required` melewati rule non-implisit;
  `sometimes` hanya memvalidasi bila key-nya ada.
- `confirmed` mencari `{field}_confirmation`.
- `bail` berhenti pada kegagalan pertama sebuah field.
- Data bersarang memakai path bertitik dan wildcard `*`. `*` juga cocok
  dengan key kosong, yang dilaporkan sebagai segmen kosong (`.role` untuk
  `{"": {"role": …}}`), dan dengan key yang memuat titik atau asterisk
  sebagai satu key, yang dilaporkan dengan titiknya apa adanya
  (`items.a.b.role` untuk `{"items": {"a.b": {"role": …}}}`); `validated()`
  menyimpannya seperti yang dikirim. Pesan kustom untuk key rule
  (`items.*.role.in`) tidak berlaku untuk key yang memuat titik, seperti di
  Laravel; pesan untuk field-nya (`items.a.b.role.in`) berlaku.
- Garis miring terbalik di depan titik menjadikan titik itu bagian dari key:
  key rule `r'a\.b'` adalah key `a.b` itu sendiri, bukan `b` di bawah `a`,
  begitu juga field yang disebut sebuah rule (`r'required_with:a\.b'`). Error,
  `validated()`, pesan kustom, dan nama kustom memakai key tanpa garis miring
  itu (`'a.b.required'`). Accessor milik `validated()` membacanya seperti rule
  menyebutnya: `data.string(r'a\.b')`, sedangkan `data.string('a.b')` adalah `b`
  di bawah `a`. Jadi satu `Field<String>(r'a\.b')` cukup untuk rule-nya,
  `data.field(k)`, pesannya (`k.on(...)`), dan namanya (`attributes: {k: ...}`).
- Bila beberapa key mengenai satu field (`items.*.qty` dan `items.0.qty`),
  rule-rulenya menjadi rule field itu bersama-sama: `numeric` pada yang satu
  membuat `max:5` pada yang lain membandingkan angkanya. Di Laravel itu
  berlaku bila key tanpa `*` ditulis lebih dulu; sesudah `items.*.qty`,
  `items.0.qty` menggantikan rule-rulenya di sana.
- `validated()` memberi apa yang disebut rule-nya. `array`, `list`, atau `map`
  yang punya rule di bawahnya berisi key yang punya rule saja
  (`'user': 'array', 'user.name': 'string'` memberi `user` dengan `name` saja);
  tanpa rule di bawahnya, isinya utuh. Bila tidak satu pun key itu dikirim,
  induknya juga tidak ada. `array:name,email` menyebut key-nya, dan induk tanpa
  salah satu rule ini (`required` saja) diberikan utuh; `array` yang punya rule di
  bawahnya tetap dipotong menjadi key itu, juga di dalam induk yang diberikan utuh.
  `Validator.includeUnvalidatedArrayKeys()` di `boot` sebuah provider membuat
  array seperti itu diberikan utuh.
- `validated()` mempertahankan bentuk tiap tingkat seperti yang dikirim:
  objek JSON tetap map dengan key-nya (juga bila key-nya angka), list
  tetap list. Di bawah rule `array`, `list()` membaca map dengan key
  `"0"`, `"1"`, ... berurutan sebagai list; map lain membuat `list()`
  melempar galat (`500`), jadi beri field itu rule `list`, yang hanya
  menerima list, agar jawabannya `422`.

## Aturan lainnya
<!-- sha256:ec070047c95c -->

- **Perbandingan:** `gt`, `gte`, `lt`, dan `lte` menerima angka jika nilainya
  numerik, atau field lain dengan tipe yang sama. Angka dibandingkan sebagai
  desimal eksak.
- **Angka:** `decimal:2` dan `decimal:0,4`, `multiple_of:5`, `min_digits:3`,
  `max_digits:5`. `integer:strict` dan `numeric:strict` menolak angka yang
  dikirim sebagai string (`'5'`), seperti setiap field form dan query.
- **Byte (Daravel):** `max_bytes:65535` (`Rules.string().maxBytes(65535)`)
  membatasi panjang string setelah di-encode sebagai UTF-8, untuk kolom yang
  dibatasi dalam byte: `TEXT` MySQL atau MariaDB menampung 65.535 byte, dan
  di bawah `utf8mb4` satu karakter memakan 1 sampai 4 byte. `max` menghitung
  karakter, sehingga `max:65535` meloloskan teks yang ditolak kolom (*Data
  too long*, sebuah `500` dalam mode strict) dan `max:16383` menolak teks
  ASCII panjang yang sebenarnya muat. Tipe lain lolos: rule mereka sendiri
  yang berlaku. Pesannya menyebut batasnya sebagai `:max` (*maksimal 65535
  byte*). Laravel tidak punya rule ini; aplikasi di sana menulis rule
  kustom.
- **Kondisi:** `required_with_all`, `required_without_all`,
  `required_if_accepted`, `present_if`, `prohibited_if`, `prohibited_unless`,
  `prohibits`.
- **Mengeluarkan field:** `exclude`, `exclude_if`, `exclude_unless`,
  `exclude_with`, `exclude_without`. Field dikeluarkan dari `validated()`, aturan
  sesudahnya berhenti, dan aturan berikutnya melihatnya sebagai tidak ada (di
  Laravel field itu tetap terlihat sampai aturan terakhir selesai:
  `required_with:company` tetap meminta di sana walaupun `company` sudah
  dikeluarkan sebelumnya, di sini tidak).
  Begitu juga elemen sebuah list (`items.*` dengan `exclude_if`): elemen lain
  mempertahankan indeksnya, dengan `null` di tempatnya. Field diperiksa menurut
  urutan Anda menulisnya, jadi aturan exclude ditulis sebelum aturan yang hendak
  dihentikannya. Laravel memeriksa key yang memuat `*` sesudah semua yang lain:
  aturan `items.*` yang ditulis sebelum `items` berjalan terakhir di sana, dan
  pertama di sini.
- **Array:** `array` menerima array JSON maupun objek JSON, sama seperti
  `array` di Laravel yang menerima array PHP apa pun; `array:name,email` hanya
  mengizinkan key tersebut (key sebuah list adalah indeksnya). `list` hanya
  menerima array JSON dan `map` (khas Daravel) hanya objek JSON. `min`, `max`,
  `between`, dan `size` menghitung jumlah item keduanya. `distinct` memutuskan
  seperti Laravel 13: pada `items.*.tags.*`, tag dari semua item dibandingkan,
  dan `1`, `1.0`, `'1.0'`, serta `true` dianggap satu nilai kecuali Anda
  menulis `distinct:strict`; `distinct:ignore_case` mengabaikan huruf besar
  kecil. `in_array:others.*` membandingkan secara ketat (`1` bukan `'1'`)
  dengan setiap nilai di bawah pola, dan `*` di sana menerima teks apa pun,
  termasuk titik. Key data yang memuat titik tetap satu key, seperti di
  Laravel: `in_array:a.b` membaca key `b` dari `a`, tidak pernah key `a.b`,
  yang hanya terjangkau oleh `*` (`in_array:a*`), dan
  `{"a.b": 1, "a": {"b": 2}}` memberi kedua nilainya kepada `in_array:*`.
  Seperti di Laravel, `in_array` tidak membaca titik yang di-escape (`a\.b`).
- **Teks:** `alpha`, `alpha_num`, dan `alpha_dash` menerima huruf dan angka dari
  semua aksara; `alpha:ascii`, `alpha_num:ascii`, dan `alpha_dash:ascii` hanya
  yang ASCII. `url` menerima `http` dan `https` (Laravel: daftar skema yang
  panjang), `url:https` atau `url:ftp,sftp` skema yang disebut. `uuid` menerima
  UUID apa pun, termasuk UUID nil dan GUID lama; `uuid:4` hanya UUID versi itu
  (1 sampai 8), `uuid:0` UUID nil, dan `uuid:max` UUID yang semuanya `f`.
- **Parameter yang memuat koma** ditulis dalam tanda kutip ganda, seperti di
  Laravel: `in:"merah, tua",biru`. Tanda kutip di dalamnya ditulis dua kali.
- **Parameter yang tidak dikenal sebuah rule** (`alpha:asci`) diabaikan, seperti
  di Laravel; `dartisan lint` melaporkannya.
- **Tanggal:** `after`, `after_or_equal`, `before`, `before_or_equal`, dan
  `date_equals` membandingkan nilai dengan tanggal (`after:2026-01-01`),
  tanggal relatif (`after_or_equal:today`), atau field lain
  (`after:start_date`), dicoba dengan urutan itu saat aturan dijalankan,
  seperti Laravel. Tanggal relatif adalah `now`, `today`, `midnight`,
  `tomorrow`, atau `yesterday` (empat yang terakhir pada tengah malam), `noon`
  (pukul 12:00), selisih seperti `+1 day`, `-2 weeks`, `+3 hours`, atau
  `1 month ago` (detik sampai tahun), atau kata kunci dengan selisih
  (`today +1 week`, `tomorrow noon`), dibaca seperti `strtotime` PHP
  membacanya: selisih menggeser jam dinding, sehingga pada hari jam berganti
  `+3 hours` dari 00:30 adalah 03:30. Tanggal ini dihitung dari `Clock.now()`, sehingga `freezeTime()`
  dan `travel()` berlaku, dalam zona waktu lokal proses, zona yang diberikan
  `DateTime.tryParse` untuk `2026-01-01`; `APP_TIMEZONE` tidak mengubahnya.
  Field bernama `today` tidak dibaca oleh `after:today`, seperti di Laravel,
  dan pesan menampilkan tanggal relatif apa adanya (`after today`). `strtotime`
  membaca lebih banyak (`next monday`, `Friday 25 December 2026`); Daravel
  tidak, dan parameter yang bukan tanggal yang dibacanya dan bukan field di
  input membuat aturan gagal. Bila parameter seperti itu tampak seperti
  tanggal, sebuah peringatan dicatat di log, sekali per parameter dan untuk
  paling banyak 256 parameter per isolate. Peringatan itu hanya menampilkan
  parameter aturan (100 karakter pertamanya, di-escape), yang memuat input
  hanya bila aturannya dibangun dari input.
  Bangun aturan ini dari teks Anda sendiri, bukan dari input: validasi tanggal
  input dengan `date` lalu bandingkan di kode. Nilainya sendiri tetap hanya
  dibaca oleh `DateTime.tryParse`, sehingga input `today` bukan tanggal.
- **Lainnya:** `timezone` atau `timezone:Asia`. Aturan ini juga menerima alias
  IANA lama seperti `Asia/Calcutta`, dan tidak mendukung `per_country`.

Aturan yang membutuhkan objek:

```dart
Rules.enum_(Status.values);
Rules.enum_(Status.values, only: [Status.draft], toValue: (s) => s.index);

Rules.unique('users', 'email').ignore(user.id);
Rules.unique('users', 'email').ignore(id, idColumn: 'staff_id');
Rules.unique('users', 'email').where((q) => q.whereNull('deleted_at'));
Rules.exists('billing.invoices', 'id').where((q) => q.where('open', true));

Rules.of(User.definition).unique(User.cols.email, ignore: user.id);
```

`Rules.of(Model.definition)` mengambil tabel dari model dan kolom dari
`cols`-nya, sehingga kolom milik model lain tidak bisa dikompilasi.

Pada list (`items.*` dengan `unique` atau `exists`), setiap item adalah
satu query, seperti di Laravel. Batasi panjang list dengan `max`
(`'items': 'array|max:100'`) dan beri indeks pada kolom yang diperiksa.
`exists` atas nilai list (`ids: [1, 3]`) adalah satu query untuk seluruh
list.

### Mode email dan `active_url`
<!-- sha256:66f011c52115 -->

`email` menerima mode dari Laravel, `email:rfc,dns` atau
`Rules.email(rfc: true, dns: true)`; setiap mode yang diberikan harus lolos,
dan `rfc` berlaku bila tidak ada mode.

- `filter` dan `filter_unicode` adalah `FILTER_VALIDATE_EMAIL` dari PHP
  (dengan `FILTER_FLAG_EMAIL_UNICODE`), dibaca dalam satu lintasan atas
  alamat, bukan dengan regex PHP, yang backtracking secara eksponensial pada
  sebagian input; hasilnya dibandingkan dengan PHP 8.3 pada lebih dari 3 800
  alamat.
- `dns` memeriksa domain seperti `DNSCheckValidation` (egulias) di Laravel:
  nama cadangan (`test`, `example`, `localhost`, `local`, ...) dan domain satu
  label gagal, dan domain itu atau salah satu nama induknya harus punya record
  MX, A, atau AAAA tanpa null MX. Seperti di Laravel, `dns` saja tidak
  memeriksa sintaks: tulis `email:rfc,dns`.
- `rfc` (dan `email` tanpa mode) adalah parser RFC dari Laravel, port dari
  egulias/EmailValidator 4: local part bertanda kutip, komentar, literal
  domain, dan domain satu label (`a@b`) lolos seperti di Laravel. `strict`
  memakai parser yang sama tanpa membolehkan peringatan RFC, sehingga
  bentuk-bentuk tadi gagal.
- `spoof` membutuhkan ICU, yang tidak ada di Dart: membangun aturannya
  melempar `UnsupportedError` (pada request pertama yang memvalidasi dengannya,
  di test, atau saat membuat OpenAPI), dan `dartisan lint` melaporkannya.

`active_url` lolos bila host dari URL punya record A atau AAAA; alamat IP
gagal, seperti di Laravel. Host-nya adalah host yang diberikan `parse_url`
PHP, dicari apa adanya seperti di Laravel: host internasional (`bücher.de`)
atau host dengan escape persen tidak dikonversi, sehingga gagal di keduanya,
di sini tanpa lookup. `email:dns` justru mengonversinya (punycode), seperti
egulias.

Keduanya membuat server mencari nama yang dikirim pengguna. Satu lookup bisa
memakan waktu sampai 2 detik, dan `email:dns` bisa perlu beberapa lookup
berturut-turut, jadi letakkan route yang memakainya di balik rate limit. Lookup berjalan lewat
`DnsResolver` yang terdaftar di container (bawaannya `SystemDnsResolver`);
di test, daftarkan `FakeDnsResolver` dari `daravel_test`, padanan
`fakeDnsLookups` di Laravel. Dua perbedaan dari PHP: lookup sistem juga
membaca `/etc/hosts`; dan di Windows, yang tidak punya `/etc/resolv.conf`
untuk menanyakan record MX, `dns` hanya melihat A dan AAAA (domain yang hanya
punya MX gagal, dan null MX tidak terlihat).

### User yang sedang login: `current_password` dan `can`
<!-- sha256:df62da86d202 -->

```dart
'current_password': Rules.required().currentPassword(), // atau guard: 'api'
'tag': Rules.required().can('attach-tag', [post]),
```

`current_password` lolos bila nilainya adalah password user yang sedang
login pada guard tersebut (guard bawaan bila tanpa argumen); guest gagal.
`Rules.can` menanyakan gate apakah user saat ini boleh menjalankan ability
dengan argumen yang diberikan lalu nilainya; seperti di Laravel, `null`,
`false`, `0`, `''`, `'0'`, dan list kosong dibuang dari argumen. Keduanya
berjalan di mana pun sebuah `Application` berjalan (request, job, command,
`TestClient`, `app.run`); `Validator` biasa di luar `Application` melempar
`StateError` yang menyebut apa yang harus didaftarkan, alih-alih meloloskan
nilainya.

Aturan yang bergantung pada input atau pada setiap elemen, seperti
`Rule::when`, `Rule::unless`, `Rule::forEach`, dan `Rule::anyOf` di Laravel:

```dart
'company': Rules.whenInput((input) => input['type'] == 'business', [
  Rules.required(),
  Rules.string(),
]),
'notes': Rules.when(
  isAdmin,
  [Rules.nullable()],
  otherwise: [Rules.prohibited()],
),
'items.*.qty': Rules.forEach(
  (item) =>
      item.value == 0 ? [Rules.integer(), Rules.min(1)] : [Rules.integer()],
),
'items.*': Rules.forEachNested(
  (item) => {
    'sku': [Rules.required()],
  },
),
'login': Rules.anyOf([
  [Rules.email()],
  [Rules.integer(), Rules.min(1)],
]),
```

Kondisi diputuskan sekali per validasi, atas seluruh input (sesudah
`prepare`). `forEachNested` memvalidasi key dari setiap elemen
(`items.2.sku`), dan key tersebut ikut masuk `validated()`. Setiap alternatif
`anyOf` divalidasi atas nilainya saja, sama seperti di Laravel: aturan di
dalamnya yang menyebut field lain tidak melihat field tersebut. `forEach` yang
terus mengembalikan `forEach` berhenti dengan galat setelah
`Validator.maxRuleNesting` (8) tingkat; Laravel tidak punya batas.

## Form request
<!-- sha256:651fffb5e810 -->

<!-- include: packages/daravel/test/docs/guide_examples_test.dart#form-request -->
```dart
final class StorePostRequest extends FormRequest {
  const StorePostRequest();

  @override
  Map<String, Object> rules(Request request) => {
    'title': Rules.required().string().max(120),
    'body': Rules.nullable().string(),
    'published': Rules.sometimes().boolean(),
  };
}
```
<!-- /include -->

`await FormRequest.run(const StorePostRequest(), request)` menjalankan
`authorize()` (403 bila mengembalikan `false`), lalu rule-nya, dan
mengembalikan data yang sudah divalidasi.
`dart run bin/dartisan.dart make:request StorePostRequest` membuatnya.

Sebagai gantinya, deklarasikan di route:
`router.postValidated('/posts', const StorePostRequest(), posts.store)`
memberikan input yang sudah divalidasi kepada handler, dan
`.validates(const StorePostRequest())` membuat handler membacanya dengan
`request.validated()`; lihat
[Routing](routing.md#validasi-dan-respons-yang-dideklarasikan).

### Input bertipe
<!-- sha256:3ff47c2bb128 -->

`make:request` menulis request bertipe: setiap input adalah konstanta
`Field<T>`, rule-nya memakai field tersebut sebagai kunci, dan input type-nya
punya satu getter bertipe per field.

<!-- include: packages/daravel/test/docs/guide_examples_test.dart#typed-request -->
```dart
final class StoreNoteRequest extends FormRequest<StoreNoteRequestInput> {
  const StoreNoteRequest();

  static const title = Field<String>('title');
  static const stars = Field<int?>('stars');

  @override
  Map<String, Object> rules(Request request) => {
    title: Rules.required().string(),
    stars: Rules.nullable().integer(),
  };
}

// <dartisan:input>
extension type const StoreNoteRequestInput(ValidatedData _data)
    implements ValidatedData {
  String get title => _data.field(StoreNoteRequest.title);
  int? get stars => _data.field(StoreNoteRequest.stars);

  Map<String, Object?> get typed => {'title': title, 'stars': stars};
}
// </dartisan:input>
```
<!-- /include -->

`await const StoreNoteRequest().validateRequest(request)` mengembalikan input
bertipe (`input.stars` adalah `int?`, dikonversi dari `'4'`).
`dart run bin/dartisan.dart request:sync` menulis ulang region
`<dartisan:input>` setelah Anda menambah, mengganti nama, atau mengubah tipe
sebuah field; `request:sync --check` tidak menulis apa pun dan keluar dengan
kode 1 bila ada region yang usang, untuk CI. Setiap
`static const x = Field<T>('key')` di kelas request mendapat getter,
bagaimanapun `dart format` membungkusnya. `Field` yang tidak bisa dibuatkan
getter (tanpa argumen tipe, key yang bukan satu string literal) disebutkan
beserta alasannya, dan `request:sync` maupun `--check` keluar dengan kode 1
sampai diperbaiki. Input type yang Anda deklarasikan sendiri, tanpa region,
dibiarkan apa adanya.

`request:sync` hanya membaca dan menulis kode sumber, sehingga `dartisan`
global menjalankannya di `dartisan_cli` milik proyek (`dart run
dartisan_cli:dartisan`) tanpa mengompilasi aplikasi. Perintah ini tetap
berjalan saat proyek tidak bisa dikompilasi, misalnya setelah Anda mengubah
sebuah request menjadi `FormRequest<StoreNoteRequestInput>` sebelum tipe itu
ada: `dartisan request:sync` menuliskannya, sedangkan `dart run
bin/dartisan.dart request:sync` mengompilasi aplikasi lebih dulu dan gagal.
Tanpa `dartisan` global, jalankan hal yang sama dari direktori proyek:

```bash
dart run dartisan_cli:dartisan request:sync
```

yang selalu berjalan, karena hanya `dartisan_cli` yang dikompilasi.
(`model:sync` juga tidak mengompilasi aplikasi: lihat
[Database](database.md#menyinkronkan-model).)

`typed` memuat setiap field menurut kunci input-nya, sudah dikonversi ke
tipe yang dideklarasikan. Tipe sebuah field dan rule-nya masih bisa tidak
cocok (`Field<int>` yang hanya `required`): validasi lolos lalu getter-nya
melempar, menjadi 500. Dengan `daravel_test`, `make:request` juga menulis
test yang menangkap hal ini:

<!-- include: packages/daravel/test/docs/guide_examples_test.dart#typed-request-test -->
```dart
test('StoreNoteRequest reads every field as its declared type', () async {
  await expectFormRequestTyped(const StoreNoteRequest(), {
    'title': 'Hello',
    'stars': '4',
  }, read: (input) => input.typed);
});
```
<!-- /include -->

Test ini sekuat contoh input-nya: tambahkan satu pemanggilan per cabang
rule yang opsional (field `nullable` yang dikirim dan yang tidak). Kegagalan
menyebut nama request, dan rule yang gagal atau field yang salah tipe,
tidak pernah nilai input-nya.

## Upload file
<!-- sha256:89f993db3551 -->

Body `multipart/form-data` di-parse saat datang: field menjadi input seperti
form, dan setiap file dialirkan ke file sementara (dihapus setelah respons)
dan muncul sebagai `UploadedFile`. Nama seperti `photos[]` dan
`user[avatar]` bersarang seperti di Laravel. File sementara itu berada di
direktorinya sendiri (`daravel-upload-…` dalam direktori sementara sistem),
yang di Linux dan macOS tidak bisa dimasuki user lain di mesin yang sama.
Server yang di-kill meninggalkan file milik request-nya; server berikutnya
yang dijalankan menghapus yang lebih tua dari satu hari.

<!-- include: packages/daravel/test/docs/guide_examples_test.dart#upload -->
```dart
router.post('/avatar', (request) async {
  final data = await request.validate({
    'avatar': Rules.required().image().max(2048),
  });
  final path = await data.file('avatar').store('avatars', disk: 'public');
  return {'url': Storage.disk('public').url(path)};
});
```
<!-- /include -->

- `request.file('avatar')` dan `request.hasFile('photos')` membaca upload;
  `all()` ikut menyertakannya. `request.uploadedFiles()` memberikan semua file
  yang dikirim, juga yang tidak diperiksa oleh rule mana pun: ambil yang Anda
  simpan dari `data` yang sudah divalidasi.
- `UploadedFile`: `clientName`, `clientExtension`, `clientMimeType` (dikirim
  client, tidak dipercaya), `mimeType` dan `extension` (dideteksi dari
  isinya), `size`, `bytes()`, `text()`, `openRead()`, `hashName()`,
  `store(directory, disk:)`, dan `storeAs(directory, name, disk:)`.
- Rule, seperti di Laravel 12: `file`, `image` (jpg, jpeg, png, gif, bmp,
  webp; `image:allow_svg` menambahkan SVG), `mimes:pdf,docx` (ekstensi dari
  tipe yang terdeteksi), `mimetypes:image/*`, `extensions:csv,txt` (nama file
  dari client), serta `min`, `max`, `size`, `between` dalam kilobyte. File
  PHP ditolak kecuali `php` dicantumkan.
- `dimensions:min_width=100,max_height=800,ratio=3/2` (atau
  `Rules.dimensions(minWidth: 100, ratio: '3/2')`) membaca ukuran dari header
  gambar seperti `getimagesize` di PHP, untuk PNG, GIF, JPEG, WebP, dan BMP;
  SVG lolos, seperti di Laravel. Hanya 256 KiB pertama dari upload yang
  dibaca: JPEG yang metadata-nya lebih panjang dari itu sebelum gambarnya
  tidak punya ukuran dan gagal, begitu pula format lain.
- Tipe dideteksi dari isinya (PDF, gambar, file Office dan OpenDocument,
  arsip, teks), tidak pernah dari nama file: file teks bernama `photo.png`
  bukan gambar.
- File compound OLE2, wadah format Office biner, diberi tipe dari stream
  di root direktorinya, seperti libmagic memberinya tipe: stream
  `Workbook` atau `Book` menjadikannya `application/vnd.ms-excel` (`xls`,
  jadi `mimes:xls` menerima workbook Excel lama seperti di Laravel),
  `WordDocument` `application/msword` (`doc`), `PowerPoint Document`
  `application/vnd.ms-powerpoint` (`ppt`), dan `EncryptedPackage`
  (`.xlsx` atau `.docx` yang dilindungi password)
  `application/encrypted`. File OLE2 lain, atau yang direktorinya tidak
  bisa dibaca, adalah `application/x-ole-storage`, yang tidak cocok
  dengan ekstensi mana pun. Stream milik objek yang disematkan tidak
  dihitung: dokumen Word yang memuat workbook adalah `doc`. Direktori
  dibaca dari file bila letaknya melewati 64 KiB pertama, paling banyak
  128 sektor.
- Teks dibedakan dari biner seperti `finfo` PHP (libmagic) membedakannya,
  dari 64 KiB pertama: UTF-8 (dengan karakter yang terpotong di 64 KiB),
  UTF-16 dengan byte order mark, dan teks 8-bit seperti Windows-1252, yang
  dipakai Excel di Windows untuk menyimpan CSV, adalah teks. Sebuah NUL,
  DEL, atau karakter kontrol selain tab, line feed, carriage return, form
  feed, vertical tab, backspace, bell, dan escape membuat file menjadi
  `application/octet-stream`, sehingga executable, arsip, dan file Office
  biner yang umum, yang byte awalnya memuat karakter seperti itu, bukan
  teks. Objek atau array JSON utuh di 64 KiB pertama adalah
  `application/json` meski ada DEL di sebuah string, karena libmagic
  menguji JSON terpisah dari teks.
- Teks adalah `text/csv` (`csv`), seperti libmagic di setiap build PHP 8.2
  sampai 8.5 menyebutnya, bila baris-barisnya yang diakhiri newline, sampai
  sepuluh yang pertama, masing-masing memuat jumlah koma yang sama di luar
  tanda kutip ganda, dua atau lebih, dan jumlahnya sedikitnya tiga; baris
  setelah yang kesepuluh, dan baris terakhir tanpa newline, tidak dibaca.
  Teks lain adalah `text/plain` (`txt`), dan file SVG, PDF, halaman, XML,
  atau JSON tetap dengan tipenya sendiri. `mimes:csv` saja menolak CSV yang
  dipisah titik koma, yang dua kolom, atau yang kurang dari tiga baris
  (sebagian build PHP menyebut dua yang terakhir CSV), dan `mimes:txt` saja
  menolak CSV, seperti di Laravel: `mimes:csv,txt` menerima keduanya.
- Batas ukuran body dari `BodyLimitsMiddleware` (default 50 MiB) mencakup
  upload; sebuah request juga menerima paling banyak 1 000 bagian, field dan file
  dihitung bersama, dan 20 file di antaranya (`HTTP_MULTIPART_MAX_PARTS`,
  `HTTP_MULTIPART_MAX_FILES`).

Di test, kirim file dengan `client.post(uri, files: {...})` (atau
`Request.fake(files: ...)`) dan buat file-nya dengan `UploadedFile.fake`:

<!-- include: packages/daravel/test/docs/guide_examples_test.dart#upload-test -->
```dart
final response = await client.post(
  '/api/avatar',
  files: {
    'avatar': UploadedFile.fake.image('me.png', kilobytes: 120),
    'photos': [
      UploadedFile.fake.image('1.png'),
      UploadedFile.fake.image('2.gif'),
    ],
  },
);
response.assertOk();
```
<!-- /include -->

<a id="where-daravel-differs-from-laravel"></a>

## Perbedaan Daravel dari Laravel
<!-- sha256:9d31698b4638 -->

### `ValidationException` adalah `HttpException`
<!-- sha256:379fc22297bd -->

`ValidationException` milik Laravel meng-extend `Exception`. Milik Daravel
meng-extend `HttpException` dengan status `422`, dan tetap begitu selama
1.x: `catch (HttpException e)`, `e is HttpException`, serta renderer atau
reporter yang didaftarkan untuk `HttpException` ikut menerima kegagalan
validasi. Tanpa renderer milik Anda sendiri, jawabannya adalah body 422
ringkas seperti di atas. Untuk menangani kegagalan validasi terpisah dari
error HTTP lain, periksa `ValidationException` lebih dulu, atau daftarkan
renderer-nya sebelum renderer untuk `HttpException`: renderer pertama yang
cocok yang menjawab.

### `boolean` menerima lebih banyak
<!-- sha256:d031ba306990 -->

`boolean` biasa meloloskan `true`, `false`, `1`, `0`, `'1'`, dan `'0'`,
seperti Laravel, dan juga `'true'`, `'false'`, `1.0`, dan `0.0`, yang
ditolak Laravel (`1.0` di JSON di-decode menjadi double).
`ValidatedData.boolean`, `maybeBoolean`, dan `field` membaca masing-masing
sebagai `bool` yang sesuai, begitu pula rule yang bergantung pada field itu:
`required_if:flag,false` mewajibkan field-nya ketika form mengirim
`flag=false`.
Karena itu payload yang divalidasi kedua framework mendapat jawaban berbeda
untuk empat nilai tersebut: kirim `true` dan `false` JSON, atau `1` dan
`0`. Untuk daftar persis milik Laravel pada `boolean` biasa, tulis `Rule`
sendiri.

`boolean:strict` (`Rules.boolean(strict: true)`; `bool` adalah alias dari
`boolean`) hanya meloloskan `true` dan `false`, seperti Laravel. Hanya
parameter pertama `strict` yang dihitung, dibandingkan persis, sehingga
`boolean:STRICT` dan `boolean:x,strict` adalah `boolean` biasa. Parser rule
Daravel men-trim setiap parameter, sehingga `boolean: strict` strict di
sini dan tidak di Laravel. Nilai form, multipart, atau query selalu berupa
string dan tidak pernah lolos `boolean:strict`; pakai `boolean` biasa
untuk input form.

### Nilai dari request ditampilkan sampai 255 karakter
<!-- sha256:bfcf9106a681 -->

Bila pesan menampilkan nilai yang dikirim request, Daravel menampilkan
paling banyak 255 karakter darinya, diikuti `...`; Laravel menampilkannya
utuh. Nilai itu adalah `:value` pada pesan `required_if`, `accepted_if`,
`declined_if`, `prohibited_if`, `missing_if`, dan `present_if` (input field
lain), serta `:unexpected` pada pesan kustom `array_keys` (key yang tidak
diizinkan rule, dibatasi sebagai satu daftar). Nilai yang 255 karakter
atau kurang ditampilkan seperti Laravel menampilkannya. Satu field bisa
muncul di pesan setiap atribut yang bergantung padanya (`items.*.x` dengan
`required_if:plan,paid`), dan batas ini menjaga ukuran pesan-pesan itu
agar tidak tumbuh seiring panjang field tersebut.

Satu karakter adalah satu code point Unicode: emoji dihitung sekali dan
tidak pernah terpotong di tengah, tetapi combining mark bisa terpisah dari
karakter sebelumnya. `Str::limit` milik Laravel mengukur lebar tampilan,
di mana karakter lebar (misalnya CJK) dihitung dua, dan membuang spasi di
ujung bagian yang disimpannya; Daravel membiarkan karakter itu apa adanya.

Yang ditulis developer di dalam rule ditampilkan utuh: `:values` dari
`in`, `:min`, `:max`, `:date`, `:format`, serta `:value` dari
`missing_unless` dan `present_unless` (nilai milik rule itu sendiri). Nama
atribut tidak dibatasi. Batas ini tidak bisa dikonfigurasi. Untuk
menghilangkan nilainya, tulis pesan kustom untuk rule itu tanpa `:value`
(`'x.required_if': 'A company needs a tax number.'`).

### Apa yang diterima sebuah rule
<!-- sha256:4f0f2604b932 -->

Dibandingkan dengan Laravel 12.75.0 rule demi rule; semua ini disengaja, atau
batas yang diketahui:

- **Angka tanpa `numeric` atau `integer`:** rule ukuran (`min`, `max`, `size`,
  `between`, `gt`, dan sejenisnya) mengukur angka JSON menurut nilainya, dan
  pesannya menyebut apa yang dikirim, untuk list "items". Laravel mengukur
  panjang angka itu sebagai teks, sehingga `min:1` menerima `0` di sana, dan
  menulis "characters" kecuali field-nya punya rule untuk tipenya. Di samping
  `array` atau `list`, pesannya adalah yang untuk item di keduanya, kecuali
  bila `gt` dan sejenisnya membandingkan dua angka. `true`, `false`, dan
  `null` tidak punya ukuran di sini dan gagal pada rule itu. Batas `min`,
  `max`, `size`, dan `between` adalah angka Dart, jadi sekitar 16 digitnya
  yang dihitung; Laravel membandingkan semuanya.
- **Hanya teks:** `regex`, `not_regex`, `alpha_num`, `alpha_dash`, `json`, dan
  `encoding` menolak angka JSON, dan `json` menolak `true`; Laravel membacanya
  sebagai teks. `encoding`
  juga menolak null, list, dan map, yang lolos di sana. `integer`
  menolak `true`, yang di Laravel dianggap `1`.
- **`bool`** adalah `boolean` dalam segala hal. Di Laravel, `required_if:flag,true`
  dan sejenisnya hanya mengenali field dengan rule `boolean`: di samping `bool`
  mereka membandingkan `"1"` dengan teks `true`.
- **`exists` dan `unique` untuk list atau map:** `exists` mencari setiap nilainya,
  dan menolak yang memuat list atau map. `unique` hanya mencari nilai pertama,
  seperti di Laravel: untuk sebuah list, pasang pada elemennya (`tags.*`). Yang
  kosong lolos keduanya. Di Laravel objek kosong "already taken", dan list di
  dalam list adalah error.
- **`exists` dan `unique` untuk `1.0` dari JSON**, yaitu cara Dart menulis double
  yang bulat, mencari `1` di MySQL, dan di PostgreSQL untuk field dengan
  `integer` atau `numeric`. Selain itu yang dicari adalah `1.0`, yaitu bentuk
  nilai itu di sini di dalam kolom teks. Laravel menulis `1`, dan mencari itu.
- **`in`** membandingkan teks yang ditulis PHP untuk sebuah nilai, seperti
  Laravel: `true` adalah `1`, `false` kosong, dan `1.0` dari JSON adalah `1`.
  `in:true` juga menerima `true`, yang ditolak Laravel. Di rule yang menghitung
  digit (`digits`, `decimal`, dan sejenisnya) `1.0` dari JSON tetap `1.0`; di
  PHP itu `1`.
- **Akhir teks:** `$` di `regex`, `decimal`, dan `url` tidak menerima ganti
  baris sesudah karakter terakhir. Milik PHP menerima satu.
- **`url`** tanpa skema menerima `http` dan `https`. Host dan path dibaca seperti
  `Uri` milik Dart membacanya, yang menerima beberapa yang ditolak Laravel
  (`http://a..b.com`, emoji di path).
- **Tanggal:** `date` membaca ISO 8601; untuk bentuk lain pakai `date_format`.
  Nilai pada `after`, `before`, `date_equals`, dan sejenisnya harus tanggal
  yang dibaca Daravel, begitu pula field lainnya: Laravel meloloskan `abc`
  pada `before:2026-01-01`. Hanya dengan `date_format` pada atributnya, field
  tanpa nilai tidak ikut dibandingkan, seperti di Laravel.
- **`uppercase`** menerima `ß`, yang tidak punya huruf besar tunggal, dan
  **`ascii`** menerima karakter kontrol.
- **Pesan:** `:index`, `:position`, dan `:ordinal-position` tidak diisi. Rule
  yang mencantumkan nilai tetapi tidak diberi satu pun (`starts_with:`) tidak
  menampilkan apa-apa di tempatnya; Laravel menampilkan "empty".
- **`validated()`** menjaga posisi elemen di list: dengan rule untuk `items.1`
  saja hasilnya `[null, …]`, sedangkan Laravel memberi map dengan key `1`. Anak
  yang ditinggalkan oleh `exclude_if` atau sejenisnya tidak membuka sisa
  parent-nya, tidak seperti di Laravel; `exclude` membukanya. Begitu pula rule
  di bawah `*` kedua yang tidak menemukan apa-apa: dengan `items.*` sebagai
  `array` dan `items.*.tags.*`, item yang dikirim tanpa `tags` kehilangan key
  lainnya di sini, sedangkan Laravel meneruskannya. Error di bawah wildcard
  datang menurut urutan elemennya.
- **Key seperti `a*b`** adalah key itu sendiri. Hanya bagian `*` yang utuh
  adalah wildcard.

### Placeholder hanya dibaca dari template
<!-- sha256:014f50440b96 -->

Daravel mencari placeholder sebuah pesan hanya di teks template-nya:
`:attribute` lebih dulu, lalu setiap parameter rule sesuai urutannya. Nama
atau nilai yang dimasukkan ke pesan ditampilkan sebagaimana tertulis,
meskipun berisi teks seperti `:max`, dan tidak membentuk placeholder
dengan teks di sebelahnya. Laravel mengganti langkah demi langkah di
seluruh pesan yang sudah terbentuk, sehingga teks seperti itu di dalam
nama atau nilai ikut diganti:

```dart
Validator(
  {'range': 50},
  {'range': 'integer|between:1,5'},
  attributes: {'range': 'Range (min:max)'},
)
```

Laravel 13 menulis `The Range (min5) field must be between 1 and 5.`, dan
Daravel `The Range (min:max) field must be between 1 and 5.`. Ini berlaku
untuk setiap template (pesan kustom, `lang/<locale>/validation.php`, baris
bawaan, baris milik `COMPAT_LARAVEL_VERSION`) dan tidak bisa
dikonfigurasi. Pesan sama dengan milik Laravel bila tidak ada nama atau
nilai yang dimasukkan ke dalamnya yang berisi titik dua, dan template-nya
tidak punya placeholder tepat sesudah titik dua (`::attribute`) atau
sesudah titik dua dan teks tanpa spasi (`:val:attribute`); tidak ada baris
bawaan yang punya. Untuk menampilkan nilai sebuah rule, tulis nilai itu di
pesannya:
`messages: {'range.between': 'The range (:min to :max) is not met.'}`.

## Padanan Laravel
<!-- sha256:160dc253151e -->

Bagian lain dari Laravel yang ikut didukung, beserta API yang bisa dicari di pub.dev.

| Laravel | Daravel | API | Catatan |
| :-- | :-- | :-- | :-- |
| `Validator::make($data, $rules)` | `Validator(data, rules)` | `Validator` |  |
| `$validator->fails()` | `await validator.fails()` | `Validator.fails` |  |
| `'date_format:Y-m-d'` | `'date_format:Y-m-d' or Rules.dateFormat(['M d, Y'])` | `DateFormatRule` | `createFromFormat('!' . $format)`, dan nilainya harus terformat kembali persis, seperti Laravel. |
| `'exclude_if:type,free'` | string yang sama, atau Rules.excludeIf('type', ['free']) | `Rules.excludeIf` |  |
| `'prohibited_if:a,b' / 'prohibits:a' / 'required_with_all:a,b'` | string yang sama | `Rules.prohibitedIf` |  |
| `['required', 'email', 'max:255']` | `Rules.required().email().max(255)` | `RuleBuilder` | Objek rule yang dirangkai, diperiksa oleh compiler. |
| `'accepted' / 'accepted_if:plan,paid' / 'declined' / 'declined_if:plan,paid'` | string yang sama, atau Rules.accepted() / acceptedIf('plan', ['paid']) / declined() / declinedIf(...) | `AcceptanceRule` |  |
