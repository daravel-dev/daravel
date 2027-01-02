<!-- source: orm.md -->
<!-- sha256:2258e83b4400 -->
# ORM

Model mengikuti API Eloquent. Karena Dart tidak punya property ajaib, setiap
model punya `ModelDefinition` statis yang menjelaskan tabel, atribut, dan
relasinya; [Database](database.md) menunjukkan model lengkap dan query
builder-nya.

## Definisi
<!-- sha256:3e9012790bed -->

```dart
final class User extends Model {
  static final ModelDefinition<User> definition = ModelDefinition<User>(
    table: 'users',
    factory: User.new,
    fillable: ['name', 'email', 'password'],
    hidden: ['password', 'remember_token'],
    casts: {'email_verified_at': Cast.dateTime, 'settings': Cast.json},
    softDeletes: true,
    relations: {
      'posts': () =>
          HasMany<Post>(() => Post.definition, foreignKey: 'user_id'),
      'roles': () => BelongsToMany<Role>(
        () => Role.definition,
        pivotTable: 'role_user',
        foreignPivotKey: 'user_id',
        relatedPivotKey: 'role_id',
      ),
    },
  );

  @override
  ModelDefinition<User> get modelDefinition => User.definition;
}
```

Static-nya bernama `definition` dan getter instance-nya `modelDefinition`,
karena Dart melarang member static dan instance dengan nama yang sama.
Pertahankan tipe eksplisit `ModelDefinition<User>` dan tulis relasi sebagai
fungsi: tanpa itu, model yang saling merujuk akan membentuk siklus inferensi
tipe.

Opsi lain: `primaryKey`, `keyType` (auto-increment, UUID, ULID, string, atau `manualInt`, yaitu
`$incrementing = false` dari Laravel), `connection`, `guarded`, `visible`, `appends`, `timestamps` dan
nama kolom `createdAt` / `updatedAt` / `deletedAt`, `perPage`, `touches`,
`withRelations` (`$with` dari Eloquent), dan `morphClass` (nama kelas
Laravel yang disimpan di kolom polimorfik, `App\Models\User` secara
default). Dua model yang `withRelations`-nya saling menyebut dimuat sampai
baris-baris yang sama muncul lagi, sedangkan Laravel terus memuat tanpa
akhir; pada salinan terakhir itu relasinya tidak dimuat. Sebutkan satu arah saja
dari pasangan seperti itu di sana dan muat arah lainnya dengan `with_`: bila
beberapa relasi kembali ke asalnya (`children` dan `parent` pada satu model,
atau user, post, dan komentar yang saling menyebut), setiap relasi diikuti lagi
di dalam relasi lainnya, dan satu `find()` bisa memakan ribuan query. Dengan `timestamps`, insert mengisi `createdAt` dan `updatedAt`
kecuali model sudah men-set-nya, seperti Laravel: yang di-set ke `null`
tetap `null`.

### UUID dan ULID
<!-- sha256:19f9ea73c235 -->

`keyType: .uuid` atau `.ulid` memberi kunci pada model baru. `uniqueIds`
melakukan hal yang sama untuk kolom selain kunci, seperti `uniqueIds()` milik
`HasUuids` dan `HasUlids` di Laravel: kunci integer untuk join, dan id untuk
pihak luar yang tidak memberi tahu berapa banyak barisnya.

```dart
static final ModelDefinition<Order> definition = ModelDefinition<Order>(
  table: 'orders',
  factory: Order.new,
  uniqueIds: {'public_id': .uuid}, // the key stays an integer
);
```

- Semua yang menyimpan model baru mengisinya: `save`, `create`,
  `firstOrCreate`, `updateOrCreate`, `create` dari sebuah relasi, dan factory.
  Yang sudah diisi dipertahankan, kecuali `null` dan teks kosong. Observer
  `creating` sudah melihatnya, begitu pula kunci `.uuid` atau `.ulid`.
  Kolomnya tidak perlu ada di `fillable`.
- `replicate` tidak menyalinnya, sehingga salinannya mendapat id sendiri.
- `insert` dan `upsert` dari `DB.table` tidak mengenal model dan tidak
  menambahkannya, seperti `insert` di Laravel. `upsert` milik Eloquent
  menambahkannya: di sini, isi `Str.uuid()` di barisnya, dan jangan sebut
  kolomnya di antara yang diperbarui.
- Route yang mengikat kolom seperti itu (`/orders/{order:public_id}`), atau
  kunci UUID atau ULID, menjawab 404 untuk nilai yang bukan id semacam itu,
  tanpa bertanya ke database.
- UUID-nya acak (versi 4), seperti yang diberikan `HasVersion4Uuids`; UUID dari
  `HasUuids` di Laravel 12 adalah versi 7, yang diawali waktu. Keduanya muat
  di kolom yang sama.
- ULID-nya berhuruf kecil, seperti dari `HasUlids`; `Str.ulid()` memberi huruf
  besar, seperti `Str::ulid()`. Sebelum 1.36 kunci `.ulid` berhuruf besar.
  Baris seperti itu tetap ditemukan dengan id-nya. Database yang membandingkan
  byte (SQLite, PostgreSQL dengan collation `C`) mengurutkan id berhuruf kecil
  sesudahnya: urutan menurut umur, kecuali bila aplikasi Laravel sudah lebih
  dulu menulis id berhuruf kecil ke tabel itu. Urutkan tabel seperti itu
  dengan `created_at`.

### Mass assignment
<!-- sha256:9fda1376caae -->

`create`, `update`, dan `fill` hanya menulis yang disebut `fillable` (atau
semua selain yang disebut `guarded`) dan membuang sisanya, seperti di
Laravel. Dalam mode debug dan di test (`APP_ENV=testing`), sebuah peringatan
di log menyebut apa yang dibuang, sekali per model dan atribut. Jalan
keluarnya bergantung pada siapa yang mengisi nilainya:

- boleh diisi oleh request: tambahkan ke `fillable`;
- hanya diisi oleh kode Anda (role, pemilik): isi langsung,
  `user['role'] = 'admin'`, atau pakai `forceFill`.

`Model.preventSilentlyDiscardingAttributes = true` saat boot melempar
`MassAssignmentException` sebagai gantinya.

### Kolom generated
<!-- sha256:a24c4309e84b -->

`generated:` menyebut kolom yang dihitung database (`virtualAs` dan
`storedAs` di migration, lihat
[Kolom generated](database.md#kolom-generated)). Database menolak nilai
untuk kolom itu, jadi save tidak menyertakannya di insert dan update, dan
`fill` (bersama `create` dan `update`) mengabaikannya, apa pun kata
`fillable` dan `guarded`, tanpa `MassAssignmentException`. Model tetap
membacanya dari barisnya, dan map dari model lain bisa diberikan utuh:

```dart
static final ModelDefinition<Person> definition = ModelDefinition<Person>(
  table: 'people',
  factory: Person.new,
  fillable: ['first', 'last'],
  generated: Person.generatedColumns,
);

final copy = await Person.create(ada.toMap()..remove('id'));
```

`dartisan model:sync` menulis `static const List<String> generatedColumns`
ke model dari tabelnya, dan memberi peringatan bila definisinya memberi
daftar lain atau tidak memberi sama sekali. Nama dibandingkan tanpa
membedakan huruf besar dan kecil, dan key dengan nama tabelnya
(`people.full_name`) atau path JSON (`meta->x`) juga menyebut kolom itu.

Kolom generated tidak pernah dirty: `isDirty`, `getDirty`, `getChanges` dan
`wasChanged` tidak menyebutnya, dan `replicate()` tidak menyalinnya. Nilai
yang di-set pada model untuknya (`setAttr`, `forceFill`) tidak ditulis, dan
save membuangnya: model menyimpan nilai yang dibacanya dari baris, atau
tidak ada nilai setelah insert. `refresh()` membaca nilai yang dihitung
database. `increment` dan `decrement` milik model (sebagai kolom atau di
`extra`) serta `update`, `increment` dan `decrement` massal dari query model
melempar `ArgumentError` yang menyebut kolom generated itu sebelum apa pun
ditulis, juga bila ditulis dengan tabelnya (`people.full_name`) atau path
JSON (`meta->x`). Query builder (`DB.table`) tidak mengenal daftar ini.

## Atribut
<!-- sha256:cc5d26f9d528 -->

Cast: `Cast.integer`, `decimal`, `boolean`, `string`, `dateTime`, `date`,
`json`, `Cast.enumeration(MyEnum.values)`, `Cast.custom(...)`, serta
`Cast.encrypted` dan `Cast.encryptedJson` ([Atribut
terenkripsi](#atribut-terenkripsi)).
`Cast.dateTimeIn('Asia/Makassar')` dan `Cast.dateIn(...)` untuk kolom tanpa
zona yang menyimpan jam dinding suatu zona, seperti yang ditulis aplikasi
Laravel dengan `app.timezone` itu: lihat [Berbagi database dengan aplikasi
Laravel yang tidak di
UTC](database.md#berbagi-database-dengan-aplikasi-laravel-yang-tidak-di-utc).
`Cast.decimalString(2)` adalah `decimal:2` dari Laravel: string `"12.50"`,
dibulatkan half up tanpa melewati double. `Cast.decimal` membaca `double`.
`Cast.json` menyimpan map atau list sebagai JSON, membiarkan string yang
berupa teks JSON apa adanya (`'[1,2]'`), dan menyimpan string lain sebagai
string JSON (`'hello'` menjadi `"hello"`, seperti Laravel menyimpan setiap
string), sehingga terbaca kembali. Laravel meng-encode setiap string,
teks JSON juga; Daravel membiarkan teks JSON agar kolom yang dibaca mentah
bisa di-set kembali. Karena itu teks yang berupa JSON dibaca sebagai JSON,
skalar juga: `'123'`, `'true'`, `'null'`, dan `'"x"'` terbaca kembali
sebagai `123`, `true`, `null`, dan `x`. String dari pengguna yang harus
tetap string di-encode dulu: `jsonEncode(value)`. `accessors:` dan `mutators:` menggantikan method atribut dari Laravel, dan
`dartisan model:sync` menulis getter dan setter bertipe dari tabel, sehingga
`user.email` adalah `String` yang dicek compiler. Tipenya mengikuti database:
di PostgreSQL kolom `timestamp` adalah `DateTime`, sedangkan di SQLite dan
MySQL kolom itu butuh `Cast.dateTime`. `created_at`, `updated_at`, dan, pada
model dengan soft delete, `deleted_at` milik model tidak butuh cast untuk
itu: accessor-nya `DateTime` di semua database, seperti yang diberikan
`getDates()` di Laravel. Kolom `decimal` tanpa cast bertipe
`Object?`, karena MySQL mengembalikannya sebagai string dan SQLite sebagai
angka; `Cast.decimalString(2)` menjadikannya `String` di semua database.

`Cast.dateTime` dan `Cast.date` menulis `DateTime` dalam format kolom, dalam
UTC, dan juga string tanggal, seperti `setAttribute` di Laravel untuk
atribut tanggal: string ISO-8601 yang diberikan `Model.toJson`
(`2024-01-03T17:15:24.000000Z`) dan bentuk SQL disimpan sebagai
`2024-01-03 17:15:24` (`Cast.date` menyimpan `2024-01-03`), sehingga client
bisa mengirim kembali apa yang diambilnya. Pecahan detik dibuang, dan offset
dikonversi ke UTC (`…T17:15:24+07:00` disimpan sebagai `10:15:24`),
sedangkan Laravel menyimpan waktunya seperti tertulis. String yang bukan
tanggal seperti itu, atau bukan tanggal yang nyata (`tomorrow`,
`2024-02-30`, offset seperti `+99:99`), ditulis apa adanya dan diserahkan ke
database; Laravel mengurai lebih banyak bentuk dan melempar exception untuk
sisanya. Ini berlaku untuk atribut model (`create`, `fill`, `update` pada
instance): `ModelQuery.update(values)` menulis nilai yang diberikan
kepadanya.

Saat membaca, kedua cast memperlakukan teks kolom tanpa zona (`2024-01-03
17:15:24`) sebagai UTC, zona yang dipakai saat menulis, dan teks dengan `Z`
atau offset sebagai instan yang disebutnya. Keduanya menerima bentuk yang
dibaca `DateTime.parse` milik Dart, tanpa zona waktu mesin: di bawah `TZ`
yang jamnya melompati satu jam, waktu di jam itu dibaca seperti tertulis.

### Atribut terenkripsi
<!-- sha256:8c4458ced54f -->

`Cast.encrypted` adalah cast `encrypted` dari Laravel, dan
`Cast.encryptedJson` adalah `encrypted:array`, `encrypted:json`,
`encrypted:collection`, dan `encrypted:object`, yang semuanya menyimpan hal
yang sama. Kolomnya berisi apa yang ditulis `Crypt.encryptString`, sehingga
aplikasi Laravel dengan `APP_KEY` yang sama bisa membacanya, dan sebaliknya,
dengan `APP_CIPHER` yang mana pun:

```dart
casts: {'national_id': Cast.encrypted, 'medical': Cast.encryptedJson},
hidden: ['national_id', 'medical'],
```

- Jadikan kolomnya `text`: 20 karakter disimpan sebagai sekitar 230, dan
  1.000 sebagai sekitar 2.000. Null disimpan sebagai null.
- Model memegang teks terenkripsi dan mendekripsinya setiap kali atributnya
  dibaca. Nilai yang tidak bisa didekripsi (kunci lain, kolom yang dulu berisi
  teks biasa) melempar `DecryptException` di situ, bukan saat barisnya dimuat;
  atributnya tetap bisa diisi nilai baru.
- `Cast.encrypted` menerima `String` atau `int`, dan mengembalikan `String`.
  `double` atau `bool` adalah `ArgumentError`: Laravel menyimpan teksnya, dan
  `false` kembali sebagai teks kosong. `Cast.encryptedJson` menjaga tipenya.
- Path JSON diisi di dalam nilai yang dipegang model, lalu seluruhnya
  dienkripsi lagi, seperti di Laravel: `user['medical->blood'] = 'O'`, dan
  begitu pula di `fill` dan `update`, bila `fillable` memuat path itu sendiri,
  serta di `extra` dari `increment`. Bila
  kolomnya berisi teks atau angka, itu `ArgumentError`, dan pada model yang
  dibaca tanpa kolomnya, `MissingAttributeException`.
- `increment` dan `decrement` atas kolomnya adalah `ArgumentError`, pada model
  maupun query-nya: database tidak bisa menambah angka yang terenkripsi. Begitu
  pula path JSON ke dalam kolom itu di `ModelQuery.update` dan di `extra` dari
  `increment`-nya. Isi atributnya, lalu simpan.
- `toJson` juga mendekripsi, begitu pula perubahan yang dicatat activity log:
  masukkan atributnya ke `hidden`, dan jangan ikutkan di log.
- Tidak ada `where` yang menemukan nilainya: teks yang sama dienkripsi menjadi
  teks lain setiap kali. Karena itu `firstOrCreate` dan `updateOrCreate` yang
  mencarinya membuat baris baru setiap kali. Untuk mencari baris, simpan hash
  berkunci dari nilainya di kolom sebelahnya. Unique index pada kolom itu juga
  tidak berguna.
- Cast adalah milik model. Yang tidak melewatinya tidak dienkripsi:
  `ModelQuery.update(values)`, kolom `extra` dari `ModelQuery.increment` dan
  `decrement`, serta `insert`, `update`, dan `upsert` dari `DB.table`, menulis
  teks biasa yang diberikan, seperti di Laravel; beri
  `Cast.encrypted.set(value)`. `pluck` mengembalikan teks terenkripsi,
  sedangkan di Laravel didekripsi: `Cast.encrypted.get(value)` membacanya.
- Log query berisi teks terenkripsi dari model yang disimpan, dan teks biasa
  dari sebuah `where`.
- `isDirty` membandingkan nilai yang sudah didekripsi, jadi mengisi nilai yang
  sama tidak menyimpan apa pun. Dengan `APP_PREVIOUS_KEYS`, nilai yang diisi
  lagi disimpan, seperti di Laravel: begitulah sebuah baris pindah ke kunci
  baru (`user['national_id'] = user['national_id']`, lalu `save`). Sebelum itu
  nilainya dibaca dengan kunci lama.
- Enkripsi adalah pekerjaan isolate, untuk setiap nilai: beberapa mikrodetik
  dengan `libcrypto` milik sistem, tetapi sekitar 0,2 ms untuk teks pendek dan
  2 ms untuk 1.000 karakter dalam `AES-256-CBC` bila pustaka itu tidak ada,
  seperti di Windows dan macOS ([Enkripsi](auth.md#enkripsi)). Ini bukan untuk
  file.

Untuk mengenkripsi kolom dengan kunci tersendiri, seperti
`Model::encryptUsing`, daftarkan `StringEncrypter` lain:
`container.instance<StringEncrypter>(Encrypter.fromAppKey(key))` di sebuah
service provider.

`attributes:` adalah `$attributes` dari Laravel: nilai bawaan yang dimiliki
setiap model baru (`attributes: {'status': 'draft'}`, nilai tersimpan sebelum
cast). `create()` menyisipkannya dan model langsung bisa membacanya.
`DEFAULT` database tidak dibaca kembali setelah insert, sehingga tanpa itu
accessor non-null seperti `String get status` melempar error pada model yang
baru dibuat sampai `refresh()` (Laravel memberi `null` di sana).
`model:sync` memberi peringatan untuk kolom seperti itu.

`model.attributes`, `model.original`, dan `model.relations` adalah map
hanya-baca yang tetap seperti saat dikembalikan, seperti array PHP yang
dikembalikan `getAttributes()` Laravel. Membacanya tidak menyalin apa pun:
model berbagi map-nya dengan map tersebut dan baru menyalinnya saat penulisan
berikutnya. List, map, atau byte yang dibaca dari model yang sudah dimuat
adalah salinan, begitu pula nilai default yang dibaca dari model baru, jadi
ubah lalu set kembali:

```dart
final meta = post.getAttr<Map<String, Object?>>('meta');
meta['views'] = 2;
post.setAttr('meta', meta); // without this, nothing is saved
await post.save();
```

Setiap kali atribut JSON atau biner dibaca, seluruh nilainya disalin atau
teksnya di-decode, jadi baca sekali ke variabel lokal sebelum perulangan.
Nilai default dengan tipe yang lebih sempit, seperti `<String, int>{}`, yang
dibaca dengan tipe itu adalah objek milik definisi sendiri, karena tidak ada
salinan yang bertipe sama: set map baru, jangan mengubah objek itu.

### Status dirty
<!-- sha256:b0aac7fcda51 -->

`isDirty()`, `getDirty()`, dan `isClean()` membandingkan atribut dengan
nilai yang dibaca seperti `originalIsEquivalent` milik Laravel, sehingga
nilai yang dibaca dalam bentuk lain bukan perubahan:

- Cast tanggal dibandingkan seperti cast itu menulisnya:
  `2026-01-02T03:04:05Z` yang dibaca dan instan yang sama yang di-set
  sama, dalam detik yang sama, atau dalam pecahan detik yang ditulis
  `dateFormat` milik model. `created_at`, `updated_at`, dan `deleted_at`
  (dengan soft delete) tanpa cast dibandingkan sebagai instan, sampai
  mikrodetik bila tidak ada `dateFormat`.
- `Cast.json` dibandingkan setelah di-decode, seperti array PHP:
  `{"a": 1}` yang dibaca dan `{'a': 1}` yang di-set sama, tetapi key dalam
  urutan lain atau `1.0` untuk `1` adalah perubahan, seperti di Laravel.
- `Cast.decimal` dibandingkan dalam `4 * PHP_FLOAT_EPSILON` (untuk nilai
  di bawah 1, dalam bagian yang sebanding dari nilainya), dan
  `Cast.decimalString` pada skalanya (`1.5` dibaca, `"1.50"` di-set).
- `Cast.integer`, `boolean`, `string`, dan `vector` membandingkan apa yang
  dibaca cast (`1` dibaca, `true` di-set).
- Tanpa cast, angka dibandingkan lewat teksnya: `5` dan `"5"` sama, `"05"`,
  `" 5"`, dan `"5.0"` tidak. `Cast.enumeration` dan `Cast.custom`
  membandingkan apa yang disimpannya dengan cara yang sama. Teks yang bukan
  nama di enum itu adalah `ArgumentError` saat di-set (`ValueError` di
  Laravel), dan terbaca null pada baris yang memuatnya.
- Nilai yang tidak bisa dibaca cast (`"soon"` pada tanggal) adalah
  perubahan.

Karena cast membandingkan apa yang dibaca atau ditulisnya, seperti di
Laravel, nilai tersimpan yang memuat lebih dari yang dipertahankan cast
dianggap sama dengan nilai tanpa kelebihan itu dan tidak ditulis ulang:
`Cast.integer` atas nilai tersimpan `5.5` sama dengan `5`,
`Cast.decimalString(2)` atas `1.501` sama dengan `1.5`, dan `Cast.date`
atas `2026-01-02 10:00:00` sama dengan jam berapa pun di hari itu.

`getChanges()` dan `wasChanged()` melaporkan update terakhir: `save()`
tanpa yang dirty mempertahankannya, dan insert membiarkannya kosong pada
model baru, sehingga observer `created` membaca `attributes` (atau
`wasRecentlyCreated`). Seperti `finishSave()` Laravel, `save()` memicu
`created` atau `updated`, lalu `saved`, lalu menyentuh pemilik `touches`
bila ia menulis sesuatu, dan baru setelah itu menyelaraskan original:
observer itu melihat `isDirty()` true untuk yang ditulis save dan
`original` seperti sebelum save. Hanya yang ditulis save yang menjadi
original, jadi nilai yang di-set observer itu tetap dirty dan ditulis oleh
`save()` berikutnya. `save()` di dalam observer hanya menulis yang belum ada
di baris. Bila observer `updating` tidak menyisakan apa pun yang dirty,
tidak ada yang ditulis dan `updated` tidak dipicu.
`replicate()` menyalin atribut kecuali key dan
timestamp (dan `deleted_at` dengan soft delete), serta relasi yang sudah
dimuat: model terkait yang sama, dalam map milik salinan sendiri.

### Serialisasi
<!-- sha256:c92fd7e6c6bf -->

`hidden:` dan `visible:` menentukan apa yang ditulis `toJson`, seperti
`$hidden` dan `$visible`, dan `appends:` menambahkan accessor ke dalamnya.
Satu instance boleh berbeda dari definisinya:

```dart
user.makeVisible(['password']); // menampilkan atribut yang hidden
user.makeHidden(['email']); // menyembunyikan satu atribut
user.append(['label']); // menambahkan accessor `label`
users.makeVisible(['password']); // ModelCollection: setiap model di dalamnya
```

Seperti di Eloquent, `makeVisible` mengeluarkan nama-nama itu dari yang
hidden, dan menambahkannya ke `visible:` hanya bila model punya daftar itu:
atribut lain tetap ada di output. `makeHidden` menang atas `visible:` dan
atas `append`. Yang terakhir menyebut sebuah atribut, `makeVisible` atau
`makeHidden`, yang berlaku. Relasi disembunyikan atau ditampilkan dengan
nama saat dimuat (`blogPosts`), bukan dengan key-nya di output
(`blog_posts`). `setVisible`, `setHidden`, `mergeVisible`, `mergeHidden`,
`makeVisibleIf`, dan `makeHiddenIf` dari Eloquent tidak ada; `makeHidden`
dan `makeVisible` tersedia pada `ModelCollection`, `append` tidak.

`toJson` menulis key relasi dalam snake_case seperti Laravel: `tipeUjian`
menjadi `tipe_ujian`. `Model.snakeAttributes = false` saat boot mempertahankan
nama yang dideklarasikan untuk seluruh aplikasi, dan `snakeAttributes: false`
pada `ModelDefinition` untuk satu model. Kolom tanggal tanpa cast masuk ke
JSON sebagai teks, seperti yang diberikan PDO (`2024-01-02 10:20:30`); kolom
yang di-cast serta `created_at`, `updated_at`, dan `deleted_at` yang ditulis
model, di setiap database dan tanpa cast, memakai ISO-8601
(`2024-01-02T10:20:30.000000Z`).

Kolom bertipe yang hanya ada di PostgreSQL masuk ke JSON sebagai teks yang
ditampilkan `::text`, seperti yang diberikan PDO: `timetz`, `interval`, `bit`,
`xml`, range (`[1,5)`), `point` (`(1,2)`) dan bentuk geometri lain, `tsvector`,
enum yang dibuat dengan `CREATE TYPE`, dan `citext`. Di Dart nilainya objek dari
`package:postgres` (`IntRange`, `Point`, `UndecodedBytes`), kecuali model
meng-cast kolom itu: `Cast.string` membaca teksnya, `EnumCast` enum-nya.
Sebagian tidak punya teks sendiri di sana, dan jawaban yang memuatnya gagal:
`money`, yang jumlah desimalnya bergantung pada `lc_monetary` server, array dari
tipe-tipe ini, composite, dan tipe extension yang disimpan sebagai byte
(`hstore`, `geometry`). Sembunyikan kolom seperti itu, atau pilih teksnya:
`selectRaw('price::text AS price')`.

Model yang ditemui lagi lewat relasinya sendiri yang sudah dimuat (post dengan
author-nya, author dengan post-nya) ditulis di sana dengan atribut dan
append-nya, tanpa relasinya, seperti di Laravel.

## Registry model
<!-- sha256:4da0d9781962 -->

`bootstrap/models.dart` mencantumkan model aplikasi, seperti registry lain
mencantumkan migrasi dan job (Daravel tidak menemukan apa pun lewat
reflection):

```dart
final List<ModelDefinition<Model>> models = [
  // <dartisan:entries>
  User.definition,
  Post.definition,
  // </dartisan:entries>
];
```

`createApp` meneruskannya ke `.withModels(models)`, dan `dartisan make:model`
menambahkan model baru ke dalamnya. `dartisan model:show Post [--json]`
(`model:show` dari Laravel 11) mencetak tabel model, atributnya beserta
tipe, cast, serta tanda fillable dan hidden, dan relasinya;
`dartisan mcp:serve` memberi agen AI data yang sama. Begitu file ini ada,
`dartisan lint` melaporkan model di `lib/app/models` yang belum
dicantumkan.

Proyek yang dibuat sebelum 1.3 bisa menambahkan file ini secara manual
(salin blok di atas, satu entri per model) beserta pemanggilan
`.withModels(models)`; sampai saat itu, semua hal lain tetap berjalan.

## Relasi
<!-- sha256:637b22b7304a -->

`HasOne`, `HasMany`, `BelongsTo`, `BelongsToMany` (dengan `withPivot` dan
`withTimestamps`), `HasManyThrough`, `HasOneThrough`, serta relasi
polimorfik `MorphOne`, `MorphMany`, `MorphTo`, `MorphToMany`, dan
`MorphedByMany` (lihat [Relasi polimorfik](#relasi-polimorfik)).

`HasManyThrough` dan `HasOneThrough` melewatkan apa yang dicapai lewat model
yang di-soft-delete: komentar pada post yang dihapus tidak termasuk komentar
milik penulisnya. `.withTrashedParents()` pada relasi itu menyertakannya,
seperti di Laravel; `withTrashed()` pada query adalah tentang model terkait
itu sendiri.

`foreignKey:` boleh dihilangkan di tempat Laravel menebaknya: `BelongsTo`
memakai nama relasi (`author` membaca `author_id`, `coAuthor` membaca
`co_author_id`), sedangkan `HasMany` atau `HasOne` memakai nama class
induknya dari `morphClass` (`user_id` pada `App\Models\User`, `blog_post_id`
pada `BlogPost`).

Contoh-contoh di bawah memakai apa yang ditulis `dartisan model:sync` ke
setiap model (lihat [Jalur relasi bertipe](#jalur-relasi-bertipe)): record
`rels` dan `cols`, dengan `User.rels.posts` mewakili `'posts'` dan
`where(Post.cols.published.eq(true))` mewakili `where('published', true)`,
nama dan tipe nilainya diperiksa compiler, serta satu getter dan satu
loader per relasi: `user.posts` (`$user->posts` di Laravel) adalah
`ModelCollection<Post>` yang sudah dimuat, dan `user.loadPosts()`
memuatnya. String tetap diterima. Beberapa method hanya menerima nama
relasi sebagai string: `related`, `relatedQuery`, `loadMissing`,
dan `relationLoaded` pada model, `withWhereHas`, `whereHasMorph` beserta bentuk
`orWhere*` dan `whereDoesntHave*`-nya, dan method pivot (`attach`, `sync`, `detach`, `toggle`,
`syncWithoutDetaching`, `updateExistingPivot`).

<!-- include: packages/daravel/test/docs/database_examples_test.dart#orm-relations -->
```dart
final users = await User.query()
    .with_([User.rels.posts, User.rels.roles]) // `with` is reserved in Dart
    .withCount(User.rels.posts)
    .whereHas(User.rels.posts, (q) => q.where(Post.cols.published.eq(true)))
    .paginate();

final user = users.items.first;
final posts = user.posts;
final drafts = await user
    .relatedQuery<Post>('posts')
    .where(Post.cols.published.eq(false))
    .get();

await user.attach('roles', [1, 2]);
await user.sync('roles', [2, 3]);
await user.detach('roles', [3]);
```
<!-- /include -->

Model yang dibuat oleh query relasi `hasMany`, `hasOne`, `morphMany`, atau
`morphOne` menjadi milik induknya, seperti di Laravel:
`user.relatedQuery<Post>('posts').create({'title': 'Hello'})` mengisi
`user_id`, begitu juga `make`, `firstOrNew`, `firstOrCreate`, `createOrFirst`,
dan `updateOrCreate`. Model yang dibuat oleh query `belongsToMany` tidak
dipasang: pakai `attach`.

`attach`, `detach`, `sync`, `toggle`, dan `updateExistingPivot` menerima key atau
model. Dari sebuah model diambil kolom yang ditunjuk pivot: `relatedKey` milik
relasinya, yaitu `id` kecuali Anda menyebut yang lain.

Bila dua request menjalankan `sync` pada relasi yang sama bersamaan, yang
belakangan juga melepas apa yang dipasang oleh yang lain, asalkan ada baris
yang sama-sama harus dilepas keduanya. Dua `sync` yang hanya memasang tidak
saling melihat, seperti di Laravel, begitu pula `sync` dalam transaksi yang
terus melihat apa yang pertama kali dibacanya (`REPEATABLE READ`, default
MySQL). Bila hanya satu dari kedua daftar itu yang boleh tersisa, awali
transaksi yang membungkus setiap `sync` dengan membaca induknya memakai
`lockForUpdate()`, sebelum membaca apa pun yang lain. Di PostgreSQL itu berlaku
pada `READ COMMITTED`, default-nya.

`load` dan `loadMissing` memuat relasi ke model yang sudah Anda punya.
`loadMissing(['posts.comments'])` memuat komentar dari post yang belum
memilikinya, juga bila post-nya sudah dimuat.
`Model.preventLazyLoading` mengubah relasi yang belum dimuat menjadi error,
sehingga query N+1 tertangkap di test.

`Model.automaticallyEagerLoad = true`, atau `withRelationshipAutoloading()` pada
satu query, membuat model dalam satu hasil dimuat bersama: `load` atau
`loadMissing` pertama pada sebuah relasi mengambilnya untuk semua model itu, dan
model yang terbawa membentuk grup sendiri.

<!-- include: packages/daravel/test/docs/database_examples_test.dart#orm-autoload -->
```dart
Model.automaticallyEagerLoad = true;

final posts = await Post.all();
for (final post in posts) {
  await post.load(Post.rels.author); // One query for the whole loop.
}
```
<!-- /include -->

`load` pertama pada model yang sudah terlayani model lain tidak membaca apa pun;
`load` berikutnya membaca ulang, seperti `load` biasa. `load('author:name')` dan
`load('author.team')` tetap hanya untuk model itu. `related` tidak pernah
menjalankan query, jadi `preventLazyLoading` berlaku seperti sebelumnya.

### Eager loading kolom tertentu
<!-- sha256:08eaa4e1a379 -->

Seperti di Laravel, `relation:column,column` hanya membaca kolom-kolom itu
dari sebuah relasi, di kedalaman berapa pun, dan juga sebagai key map di
samping constraint:

```dart
await Post.query().with_(['user:id,name', 'comments:id,post_id,body']).get();
await User.query().with_(['posts:title', 'posts.comments:body']).get();
await Post.query().with_({
  'comments:id,post_id,body': (q) => q.latest().limit(5),
}).get();
```

Bila pilihan kolom melupakan key yang dipakai untuk mencocokkan relasi
(`with('user:name')`), Laravel meninggalkan relasinya kosong, sedangkan
Daravel menambahkannya: owner key dari `BelongsTo`, foreign key dari
`HasMany`, key yang dibaca tingkat berikutnya pada eager load bersarang
(`posts.id` di atas), dan foreign key yang dibutuhkan relasi dari sebuah
`select([...])` di query root. Kolom pivot dari `BelongsToMany` dan key
perantara dari `HasManyThrough` tetap dipilih, dan kolom-kolomnya diberi
nama tabel, sehingga `id` tidak pernah ambigu.

### Limit per parent
<!-- sha256:496688191650 -->

`limit` atau `offset` di dalam constraint eager load berlaku untuk setiap
parent, seperti limit di Laravel 11: contoh di atas memuat lima komentar
terbaru dari setiap post, bukan lima komentar secara total. (Laravel
menerapkan `offset` tanpa limit ke seluruh batch; Daravel juga
menerapkannya ke setiap parent.) Baris relasi setiap
parent diberi nomor dengan `ROW_NUMBER() OVER (PARTITION BY ...)` setelah
global scope model relasinya diterapkan, menurut urutan constraint, dan
setiap parent menyimpan baris setelah offset-nya sampai limit-nya. Baris
yang seri diurutkan menurut primary key model relasinya dengan arah urutan
terakhir, naik bila tidak ada urutan atau urutan terakhirnya raw
(`orderByRaw`); constraint yang dikelompokkan (`groupBy`) tidak punya
pengurut tambahan. Nomor itu tidak pernah sampai ke model: tidak ke
atributnya, `toJson()`, atau status dirty-nya.

```dart
// The second and third latest comments of every post.
await Post.query().with_({
  'comments': (q) => q.latest().offset(1).limit(2),
}).get();
```

Ini berlaku untuk setiap relasi yang memuat banyak parent sekaligus:
`HasMany`, `HasOne` (juga dengan `ofMany`), `BelongsToMany` beserta
pivot-nya, `HasManyThrough`, `HasOneThrough`, `MorphMany`, `MorphOne`,
`MorphToMany`, dan `MorphedByMany`. Daravel juga menerapkannya pada
`BelongsTo` dan `MorphTo`, yang di Laravel limit-nya berlaku untuk seluruh
batch: setiap parent-nya punya paling banyak satu model, jadi `offset(1)`
membuatnya kosong. Query yang bukan eager load, seperti
`post.relatedQuery('comments').limit(5)`, tetap memakai `LIMIT` biasa.

Baris diberi nomor di atas apa yang dipilih constraint, jadi urutan menurut
alias dari kolom yang dipilih (`selectRaw('points * 10 AS weight')`, atau
`points * 10 weight` tanpa `AS`, atau kolom `withCount`) mengurutkan nilai
yang diterima model, yang dihitung sekali. Nama kolom tanpa tabel dibaca
dari tabel relasinya: urutkan menurut kolom pivot atau tabel perantara
dengan nama lengkapnya (`role_user.created_at`). Urutan yang tidak ada di
kolom yang dipilih (kolom yang tidak dipilih, `orderByRaw`) ikut dipilih
dengan nama berawalan `__daravel_`, lalu dibuang dari baris. Urutan raw
boleh menyebut alias secara tunggal (`orderByRaw('score DESC')`), seperti
yang diizinkan PostgreSQL; urutan raw yang memakai alias di dalam ekspresi
(`score * 2`) ditolak, karena alias itu tidak bisa dibaca di tempat
ekspresinya dipilih. Daravel mencadangkan awalan itu: constraint dengan
limit yang memilih nama seperti itu ditolak.

Constraint `DISTINCT` dibuat distinct lebih dulu, jadi hanya bisa diurutkan
menurut apa yang dipilihnya, menurut kolom atau alias (`role_user.created_at`
membaca `pivot_created_at` yang dipilihnya); urutan lain, seperti ekspresi
raw, ditolak. Baris yang seri hanya diurutkan menurut primary key bila
constraint itu memilih key tersebut, dengan alias apa pun: tanpa key itu,
baris seri dari satu parent tidak punya urutan tetap. Kolom yang dipakai
relasi untuk mencocokkan barisnya (key parent, key pivot, dan key tabel
perantara) dipilih lagi setelah global scope model relasinya dijalankan,
walaupun scope itu mengganti kolom yang dipilih. Union atau row lock di
constraint yang punya limit ditolak dengan `UnsupportedError`.

Fitur ini butuh window function: PostgreSQL, MySQL 8.0.2, MariaDB 10.2,
atau SQLite 3.25 ke atas. Di server yang lebih lama, eager load melempar
`UnsupportedError` sebelum query dijalankan, alih-alih mengembalikan
sebagian baris saja. Versi server dibaca sekali per driver database,
jadi failover ke server yang lebih lama di belakang driver yang sama tidak
diperiksa ulang; eager load di dalam transaksi membacanya lewat koneksi
transaksi itu.

### Query keberadaan bersarang
<!-- sha256:548b7403634e -->

`whereHas`, `orWhereHas`, `has`, `whereDoesntHave`, `orWhereDoesntHave`,
`doesntHave`, dan `withWhereHas` menerima relasi bersarang, sedalam apa pun.
Setiap level menjadi `EXISTS` di dalam level sebelumnya, batasannya berlaku
pada level terakhir, dan soft delete serta global scope berlaku di setiap
level:

<!-- include: packages/daravel/test/docs/database_examples_test.dart#orm-nested-where-has -->
```dart
// Users with at least one approved comment on one of their posts.
final users = await User.query()
    .whereHas(
      User.rels.posts.comments,
      (q) => q.where(Comment.cols.approved.eq(true)),
    )
    .get();
```
<!-- /include -->

Batasannya ditempatkan setelah kondisi yang mengikat baris relasi ke
parent-nya, di dalam tanda kurung bila memuat `OR`, seperti yang dilakukan
`callScope` di Laravel: `whereHas('posts', (q) => q.where(a).orWhere(b))`
menjadi `EXISTS (... WHERE posts.user_id = users.id AND (a OR b))`, lalu
diikuti scope dari model relasinya. Batasan `whereHasMorph`, `withCount`,
dan aggregate lainnya dikelompokkan dengan cara yang sama. Dua kasus lebih
ketat daripada di Laravel, sehingga ikatan ke parent juga berlaku untuk
keduanya: batasan yang diawali `orWhere` tetap digabung dengan `AND`
(Laravel menggabungkannya dengan `OR`), dan batasan yang diakhiri local
scope (`q.where(a).orWhere(b).scope('published')`) dikelompokkan sebagai
satu kesatuan. `OR` di dalam SQL mentah pada batasan
(`q.whereRaw('a = ? OR b = ?')`) tidak dapat dikenali, dan ikatan ke parent
hanya berlaku untuk cabang pertamanya: tulis di dalam tanda kurung.

Batasan eager load (`with_({'posts': (q) => ...})`) juga dikelompokkan.
Laravel tidak mengelompokkannya: `OR` di sana melewati key relasi itu sendiri
dan tipe morph-nya, sehingga user bisa mendapat komentar milik post dengan id
yang sama. Kondisi yang ditambahkan ke `relatedQuery` tidak dikelompokkan
sendiri, seperti di Laravel: `OR` di sana hanya dibatasi oleh global scope dan
soft delete dari model relasinya, yang tetap berlaku untuk setiap cabang.
Masukkan `OR` seperti itu ke dalam
kelompok, `q.where((QueryBuilder g) => g.where(a).orWhere(b))`, agar tetap
terbatas pada baris dari parent-nya.

Relasi ke model yang sama (`Category` dengan `parent` dan `children`, user
yang mengikuti user) juga bisa: tabel di dalamnya mendapat alias, seperti
`laravel_reserved_N` dari Laravel, sehingga `whereHas('children')`
membandingkan child dengan parent di luarnya, bukan dengan dirinya sendiri.

### Jalur relasi bertipe
<!-- sha256:14a31c1779e9 -->

`dartisan model:sync` menulis record `rels` ke setiap model
(`User.rels.posts`, sebuah `RelationToken<User, Post>`) dan, sesudah kelasnya,
ekstensi `<Model>RelationPath` dengan satu getter per relasi. Jalur lalu
terbaca seperti string yang diwakilinya, editor menawarkan relasi setiap
model secara bergiliran, dan langkah yang tidak mengikuti modelnya tidak
lolos kompilasi:

<!-- include: packages/daravel/test/docs/database_examples_test.dart#orm-relation-paths -->
```dart
final users = await User.query()
    .with_([
      // 'posts.comments.author'
      User.rels.posts.comments.author,
      // 'posts:id,title'
      User.rels.posts.only([Post.cols.id, Post.cols.title]),
    ])
    .whereHas(User.rels.posts.comments)
    .get();
```
<!-- /include -->

Saat runtime, jalur adalah string-nya, sehingga `with_`, `whereHas`, `has`,
`load` dan yang lain berperilaku persis seperti dengan
`'posts.comments.author'`, yang tetap diterima. `nested(...)` membangun jalur
yang sama dari token (`User.rels.posts.nested(Post.rels.comments)`), untuk
jalur yang disusun saat runtime.

- **Impor.** Getter untuk `Post` ada di `post.dart`, jadi file yang memakai
  `User.rels.posts.comments` mengimpornya. Proyek baru punya
  `lib/app/models/models.dart`, yang meng-export semua model dan dijaga
  `make:model`; satu impor membawa semua jalur. Di proyek lama `model:sync`
  menyarankan untuk menambahkannya.
- **Nama.** Relasi yang namanya sama dengan anggota `RelationToken` (`name`,
  `nested`, `only`, atau anggota `Object`) tidak mendapat getter, karena
  anggota itu selalu menang; `model:sync` memberi peringatan, dan
  `nested(...)` tetap bisa menjangkaunya.
- **`MorphTo`.** Modelnya baru diketahui saat runtime, jadi jalur berhenti di
  sana; lanjutkan dengan `nested(...)` atau string.
- **Relasi yang tidak terbaca `model:sync`** (closure dengan body, relasi yang
  dibangun lewat fungsi bantu) tidak mendapat entri `rels` maupun getter, dan
  `model:sync` menyebutkannya.
- **Yang diperiksa.** Jalur relasi dan predikat kolom
  (`User.cols.age.gte(18)`) diperiksa compiler. Bentuk dua argumen
  `where(User.cols.firstName, 'Budi')` memeriksa nama kolom tetapi tidak
  tipe nilainya: `where(User.cols.age, 'abc')` tetap lolos kompilasi.

### Agregat relasi
<!-- sha256:d113ceabb15d -->

`withCount`, `withSum`, `withAvg`, `withMin`, `withMax`, dan `withExists`
menambahkan satu kolom per relasi, dengan nama seperti di Laravel
(`posts_count`, `orders_sum_total`, `orders_exists`);
`'orders as paid_orders'` memilih namanya, dan map menambahkan batasan:

<!-- include: packages/daravel/test/docs/database_examples_test.dart#orm-aggregates -->
```dart
final users = await User.query()
    .withCount(User.rels.posts)
    .withSum(User.rels.orders, Order.cols.total)
    .withMax({
      User.rels.orders: (ModelQuery<Model> q) =>
          q.where(Order.cols.paid.eq(true)),
    }, Order.cols.total)
    .withExists(User.rels.orders)
    .get();
```
<!-- /include -->

`*_exists` terbaca sebagai `bool`. Jumlah dan rata-rata dikembalikan apa
adanya dari driver: angka di SQLite, string untuk hasil `DECIMAL`/`numeric`
di MySQL dan PostgreSQL, sama seperti PDO di Laravel. `select()` sesudahnya
mempertahankan kolom-kolom ini; di Laravel kolom itu hilang.

### Tambahan untuk relasi
<!-- sha256:d0958582fef2 -->

```dart
BelongsTo<User>(() => User.definition, foreignKey: 'user_id').withDefault();
BelongsTo<User>(() => User.definition)
    .withDefault((post) => User()..setAttr('name', 'Guest'));

HasOne<Order>(() => Order.definition, foreignKey: 'user_id').latestOfMany();
HasOne<Attempt>(() => Attempt.definition).latestOfMany('score');
HasOne<Order>(() => Order.definition).oldestOfMany();
HasOne<Attempt>(() => Attempt.definition).ofMany('score', 'max');

await user.syncWithoutDetaching('roles', [1, 2]);
await user.toggle('roles', [1, 2]);
await user.updateExistingPivot('roles', 1, {'note': 'x'});

await user.sync('roles', {
  1: {'expires': true},
  2: null, // hanya id-nya
});
```

`sync` dan `toggle` mengambil setiap id sekali dan menulis detach serta attach
dalam satu transaksi, berupa savepoint bila sudah ada transaksi terbuka: insert
yang gagal membiarkan pivot seperti semula. Seperti di Laravel, `attached`
memuat id sesuai urutan yang diberikan dan `detached` sesuai urutan yang
dikembalikan pivot (di Laravel dengan key yang dimilikinya di sana, sehingga
JSON-nya bisa berupa objek bila ada baris yang tetap), dan `'1'` adalah id
`1`: id dari sebuah form bisa diberikan apa adanya, dan baris yang tetap ada
mempertahankan kolom lainnya. Baris dalam jumlah banyak ditulis bertahap
sesuai batas database, juga untuk `attach` dan `detach`.

`attach`, `sync`, `syncWithoutDetaching` dan `toggle` juga menerima map berisi
id beserta kolom pivot masing-masing: `sync([1 => ['expires' => true], 2])`
milik Laravel. Kolom itu ditulis ke baris id yang di-attach. Kedua sync juga
menulisnya ke baris id yang sudah ter-attach, dan memuat id itu di `updated`
bila barisnya berubah. Key dari map yang dibaca dari JSON berupa string, yang
menunjuk id yang sama.

Dalam JSON, pivot yang memiliki `created_at` memuat kolom itu dan `updated_at`
sebagai tanggal (`2026-01-02T03:04:05.000000Z`), sama seperti timestamp sebuah
model; kolom lainnya apa adanya dari driver, seperti di Laravel.

`withDefault` menggantikan owner yang tidak ada saat relasi dimuat, dan tidak
disimpan.

`latestOfMany`, `oldestOfMany` dan `ofMany` memilih satu baris dari tiap parent,
seperti di Laravel, dan relasinya hanya berisi baris itu:

- `relatedQuery` membaca, menghitung, mengubah dan menghapus baris terpilih;
  `whereHas`, `withCount` dan `withSum` hanya melihat baris itu; eager loading
  membaca baris terpilih dari semua parent dalam satu query.
- Baris dipilih lebih dulu, baru kondisi Anda menyaringnya:
  `user.relatedQuery<Order>('latestOrder').where('status', 'paid')` tidak
  menemukan apa pun bila order terakhir belum dibayar. Query itu tidak mencari
  order terakhir yang sudah dibayar.
- Baris dengan nilai sama diurutkan menurut primary key. Baris tanpa nilai
  (`NULL`) tidak pernah dipilih.
- Baris yang disembunyikan global scope model terkait, termasuk baris soft
  delete, tidak ikut dipilih. `withTrashed()` dan `withoutGlobalScopes()` pada
  query tidak mengubah pilihan itu.

`updateQuietly` dan `deleteQuietly` tidak memicu event, sama seperti
`saveQuietly`. Global scope di `namedGlobalScopes` dilepas dengan
`withoutGlobalScope('active')`, dan `whereNone(['a', 'b'], 'like', '%x%')` memilih
baris yang tidak satu pun kolomnya cocok.

## Relasi polimorfik
<!-- sha256:324c8557bc5f -->

Relasi polimorfik memungkinkan satu tabel dimiliki beberapa model: komentar
pada post dan video, gambar dari user dan produk, tag yang dipakai bersama
oleh semuanya. Baris child menyimpan tipe pemiliknya di `{name}_type` dan
key-nya di `{name}_id`, persis seperti Laravel menyimpannya, sehingga kedua
framework bisa membaca baris yang sama.

```dart
// Migrasi
schema.create('comments', (table) {
  table.id();
  table.morphs('commentable'); // commentable_type, commentable_id + index
  table.text('body');
});

// Post (dan Video, dengan cara yang sama)
'comments': () =>
    MorphMany<Comment>(() => Comment.definition, morphName: 'commentable'),
'image': () => MorphOne<Image>(() => Image.definition, morphName: 'imageable'),
'tags': () => MorphToMany<Tag>(
  () => Tag.definition,
  morphName: 'taggable',
  relatedPivotKey: 'tag_id',
),

// Comment: pemiliknya, sebuah Post atau Video
'commentable': () =>
    MorphTo(types: [() => Post.definition, () => Video.definition]),

// Tag: kebalikan dari morphToMany
'posts': () => MorphedByMany<Post>(
  () => Post.definition,
  morphName: 'taggable',
  foreignPivotKey: 'tag_id',
),
```

- `MorphMany` / `MorphOne` bekerja seperti `HasMany` / `HasOne`, disaring
  berdasarkan tipe pemilik: eager loading, `relatedQuery`, `whereHas`,
  `withCount`, dan `create(parent, db, attributes)`, yang mengisi kedua
  kolom morph.
- `MorphTo` memuat pemilik setiap baris, satu query per tipe yang tersimpan
  saat eager loading, dan relasi bersarang
  (`with_(['commentable.author'])`) dimuat per tipe. `associate(child,
  owner)` dan `dissociate(child)` mengisi kolomnya dan relasi yang dimuat,
  seperti pada `BelongsTo`;
  `touches: ['commentable']` memperbarui timestamp pemiliknya.
- `MorphToMany` / `MorphedByMany` bekerja seperti `BelongsToMany` (`attach`,
  `detach`, `sync`, `withPivot`) dengan kolom tipe di tabel pivot
  (`{name}s` secara default, di sini `taggables`).
- `whereHasMorph('commentable', [Post.definition], (q, type) => ...)`,
  `whereDoesntHaveMorph`, dan bentuk `orWhere*`-nya meng-query pemiliknya.
  Pada `MorphTo`, `whereHas` dan `whereDoesntHave` mengecek setiap tipe yang
  dikenal relasi itu.

Tipe yang disimpan adalah `morphClass` dari model (`App\Models\Post` secara
default, seperti nama kelas di Laravel). Daftarkan alias seperti di
Laravel; baris yang masih menyimpan nama kelas tetap bisa di-resolve:

```dart
Relation.morphMap({
  'post': () => Post.definition,
  'video': () => Video.definition,
});
// Atau, agar setiap model polimorfik wajib punya alias:
Relation.enforceMorphMap({
  'post': () => Post.definition,
  'video': () => Video.definition,
});
```

Dart tidak punya reflection, jadi `MorphTo` tidak bisa mengubah nama kelas
yang tersimpan menjadi model dengan sendirinya: setiap kemungkinan pemilik
harus dicantumkan di `types:` atau di morph map. Karena alasan yang sama,
`whereHas` pada `MorphTo` mengecek tipe-tipe yang dicantumkan, sedangkan
Laravel membaca tipe yang berbeda-beda dari tabelnya.

## Scope, soft delete, dan event
<!-- sha256:f8e06db7818b -->

- Local scope (`scopes:`) dipanggil dengan `query.scope('published')`;
  `globalScopes:` dan `namedGlobalScopes:` berlaku untuk setiap query.
  Seperti `callScope` di Laravel, kondisi yang ditulis sebelum sebuah scope
  dan kondisi dari scope itu masing-masing diberi tanda kurung bila memuat
  `OR`, sehingga scope berlaku untuk setiap cabang query:
  `where(a).orWhere(b)` pada model dengan global scope `s` menjadi
  `(a OR b) AND s`, dan local scope `c OR d` setelah `where(a)` menjadi
  `a AND (c OR d)`. Local scope yang diawali `orWhere` digabung dengan `OR`,
  seperti di Laravel. Bentuk `or…` lainnya (`orWhereNull`, `orWhereIn`,
  ...) dikelompokkan dengan cara yang sama: pada model dengan soft delete,
  `where(a).orWhereNull(b)` menjadi `(a OR b IS NULL) AND deleted_at IS NULL`.
- Global scope diterapkan pada salinan query setiap kali query dijalankan,
  sehingga query dapat ditambah lalu dijalankan lagi, dan scope yang punya
  efek samping berjalan sekali per eksekusi. Setiap scope berjalan pada
  daftar kondisi yang kosong dan kondisinya ditambahkan sebagai satu
  kelompok, sehingga scope tidak dapat membaca atau menghapus kondisi yang
  ditulis sebelumnya (scope yang menghapus kondisi mendapati daftar kosong:
  `wheres.removeLast()` melempar error), dan global scope yang diakhiri
  local scope (`q.where('team_id', id).scope('active')`) dikelompokkan
  sebagai satu kesatuan. Global scope yang diawali `orWhere` tetap
  digabung dengan `AND`. Kedua hal ini lebih ketat daripada di Laravel,
  tempat kelompok scope di dalamnya dan `OR` di awal dapat menjangkau
  kondisi query itu sendiri. Bila sebuah local scope melempar error,
  kondisi where, pengaturan global scope dan soft delete, eager load, serta
  kolom `withCount` (dan aggregate lainnya) pada query dikembalikan seperti
  sebelumnya; perubahan lain dari scope itu (pengurutan, join, limit) tetap
  ada.
- `OR` yang ditulis di dalam SQL mentah (`whereRaw('a = ? OR b = ?')`)
  tidak dapat dikenali: tulis di dalam tanda kurung
  (`whereRaw('(a = ? OR b = ?)')`), atau scope hanya berlaku untuk cabang
  terakhirnya, seperti di Laravel.
- Dengan `softDeletes: true`, `delete()` mengisi `deleted_at`, query
  melewati baris yang terhapus (kondisi `deleted_at IS NULL` dikelompokkan
  seperti global scope), dan `withTrashed()`, `onlyTrashed()`,
  `withoutTrashed()`, `restore()`, serta `forceDelete()` memberi efek yang
  sama seperti di Laravel. `withTrashed()` dan `withoutGlobalScopes()` hanya
  melepas `deleted_at IS NULL` bawaan; `onlyTrashed()` menambahkan
  `deleted_at IS NOT NULL` dan `withoutTrashed()` menambahkan
  `deleted_at IS NULL`, dan keduanya tidak dilepas oleh pemanggilan
  sesudahnya: jadi `onlyTrashed().withTrashed()` dan
  `onlyTrashed().forceDelete()` hanya menjangkau baris yang sudah di-soft
  delete, `withoutGlobalScopes().withoutTrashed()` hanya baris yang masih
  aktif, dan `onlyTrashed().withoutTrashed()` tidak menjangkau baris apa
  pun. Perbedaannya dengan Laravel: kondisi `onlyTrashed()` dan
  `withoutTrashed()` berlaku untuk seluruh query apa pun urutan
  pemanggilannya (Laravel menambahkannya di tempat dipanggil);
  `forceDelete()` pada query tetap menerapkan global scope, yang dilewati
  oleh `forceDelete` pada builder Laravel; `restore()` hanya menulis
  baris yang sudah di-soft delete, sedangkan `restore` di Laravel
  (`withTrashed` lalu update) menulis setiap baris yang cocok; dan kondisi
  soft delete tidak punya nama scope, sehingga
  `withoutGlobalScope('SoftDeletingScope')` tidak mengubah apa pun,
  sedangkan `withoutGlobalScope(SoftDeletingScope::class)` di Laravel sama
  dengan `withTrashed()`: panggil `withTrashed()`.
- Model yang sudah ada mencari barisnya berdasarkan key saat model dibaca
  atau terakhir disimpan, seperti `getKeyForSaveQuery()` dan
  `getKeyForSelectQuery()` di Laravel: `save()`, `delete()` (termasuk soft
  delete), `forceDelete()`, `refresh()`, dan `fresh()` (model yang tidak
  menyimpan key tersebut memakai key yang sekarang). Key yang diubah pada
  model dan belum disimpan ditulis ke baris itu oleh `save()`, tidak
  dipakai untuk mencari barisnya. Bila query lain sudah
  menghapus baris itu lebih dulu, save yang mengubah key melempar
  `ModelNotFoundException` dan model tetap memegang key lamanya (Laravel
  mengambil key yang baru, yang bisa jadi milik baris lain); save yang tidak
  mengubah key tidak menulis apa pun dan mengembalikan `true`, seperti di
  Laravel.
  Soft delete menulis
  `deleted_at` (dan `updated_at` bila timestamps aktif) dan hanya
  menandai kolom itu tersimpan, seperti di Laravel: perubahan lain yang
  belum disimpan tetap dirty, dan `restore()`, yang menyimpan lewat
  `save()`, menuliskannya saat itu. `model.keyForSaveQuery` adalah key
  tersebut, untuk kode yang membersihkan data sesudah delete: paket
  permission, media library, dan activity log memakainya untuk menyebut
  barisnya saat membersihkan data sesudah delete-nya atau mencatatnya,
  `makeSearchable()` Scout menulis embedding ke baris itu, assertion
  model di `daravel_test` (`assertModelExists`, `assertModelMissing`,
  `assertSoftDeleted`, `assertNotSoftDeleted`) memeriksanya, dan
  `model:sync` tidak menulis accessor dengan nama itu. Relasi dan query
  tentang model (`media()`, `activities()`, `hasMany`) membaca dengan key
  yang dipegangnya sekarang, seperti di Laravel.
- Model yang tidak ada barisnya, karena belum pernah disimpan atau sudah
  dihapus, di-insert oleh `save()`. `update()` padanya mengembalikan `false`
  tanpa mengisi atau menulis apa pun, dan `refresh()` mengembalikannya apa
  adanya, seperti di Laravel.
- Model yang dibaca tanpa key-nya (`select(['title'])`) bisa dibaca, tidak bisa
  ditulis: `save()` yang membawa perubahan, `delete()`, `forceDelete()`,
  `restore()`, `refresh()`, `fresh()`, dan `increment()` melempar
  `MissingAttributeException` yang menyebut kolomnya, juga bila key baru diisikan
  ke model itu sesudahnya. Laravel akan menulis ke baris milik key itu. Tambahkan
  key-nya ke `select`.
- Observer (`observers:`) menerima `creating`, `created`, `updating`,
  `updated`, `saving`, `saved`, `deleting`, `deleted`, `restoring`,
  `restored`, `forceDeleting`, dan `forceDeleted`; mengembalikan `false`
  dari hook `*ing` membatalkan operasinya. `forceDelete()` memicu
  `forceDeleting`, lalu `deleting` dan `deleted` seperti setiap delete,
  lalu `forceDeleted`, seperti di Laravel: `model.isForceDeleting` bernilai
  true di dalam `deleting` dan `deleted` itu, untuk observer yang memisahkan
  soft delete dari penghapusan permanen. Model tanpa soft delete hanya
  memicu `deleting` dan `deleted` untuk itu. Pada model yang sudah ada,
  `model.increment()` dan `decrement()` memicu `updating` dan `updated`
  (bukan `saving` dan `saved`), seperti di Laravel, dan menulis baris
  berdasarkan key saat model dibaca atau terakhir disimpan, tanpa global
  scope; model yang
  belum ada ditulis berdasarkan key yang dipegangnya, tanpa event, dan
  model tanpa key melempar `StateError` (simpan dulu) di mana Laravel akan
  menaikkan setiap baris tabelnya.
  `model.withoutEvents(() => model.increment('views'))` membuatnya senyap.
  Observer `updating` atau `updated` yang meng-increment model yang
  diamatinya perlu bentuk itu, karena tanpa itu ia berjalan lagi untuk
  tulisannya sendiri. Seperti di Laravel, database sendiri yang menaikkan
  kolomnya (`hits = hits + 1`), sehingga nilai yang diset observer
  `updating` untuk kolom itu bukan yang ditulis (berikan di `extra` untuk
  menulisnya), kolom `NULL` tetap `NULL`, dan nilai `extra` lainnya
  (kecuali `updated_at`) tetap dirty sesudah penulisan. Pada model yang
  sudah ada, increment atas primary key, atau menulisnya lewat `extra`
  (dengan namanya, huruf besar atau kecil kecuali di PostgreSQL, dengan
  nama tabel model, atau sebagai path JSON ke dalamnya), melempar error;
  SQL lain yang mencapainya, seperti `rowid` di SQLite, tidak terlihat.
  Model menambahkan jumlahnya ke nilai yang dipegangnya seperti PHP: angka,
  atau teks yang berupa angka, dengan hanya spasi putih PHP di sekitarnya
  (`"5"` menjadi `6`, `" 1e3"` menjadi `1001.0`). Nilai `Cast.decimalString`
  ditambah secara tepat, tanpa double, lalu dibulatkan half up pada jumlah
  digit cast (`"1.50"` ditambah `0.005` menjadi `"1.51"`). Teks lain
  melempar `ArgumentError` sebelum apa pun ditulis: heksadesimal, `NaN`,
  `1_000`, spasi no-break di sekitar digit, dan teks yang hanya diawali
  angka (`"5abc"`, yang di PHP ditambah dengan peringatan).
- Global scope membatasi apa yang dibaca, diperbarui, dan dihapus, bukan apa
  yang di-insert atau di-upsert lewat builder
  (`Post.query().builder.upsert(...)`), seperti di Laravel: isi sendiri kolomnya.
- Global scope membatasi baris mana yang disentuh penulisan massal dari
  query model (`update`, `increment`, `decrement`, `delete`,
  `forceDelete`, `restore`), bukan apa yang ditulisnya, dan penulisan
  massal tidak memicu event model, sama seperti Laravel:
  `Post.query().where('id', id).update({'tenant_id': other})` akan
  memindahkan baris yang terlihat oleh tenant ke tenant lain. Dengan
  timestamps, `update`, `increment`, dan `decrement` ikut menulis
  `updated_at`, kecuali nilai yang diberikan (untuk dua yang terakhir
  argumen ketiganya) menyebut kolom itu.
  `bulkWriteGuards:` pada definisi melihat setiap penulisan massal lebih
  dulu (`write.kind`, `write.values` yang hanya-baca beserta `updated_at`
  yang ditambahkan model, `write.query`) dan menolaknya dengan melempar
  error, sehingga tidak ada yang ditulis:

  ```dart
  bulkWriteGuards: [
    (write) {
      if (write.writes('tenant_id')) {
        throw StateError('tenant_id cannot be changed in bulk');
      }
    },
  ],
  ```

  `write.kind` bernilai `delete` untuk soft delete (nilainya adalah
  timestamp) maupun hard delete (tanpa nilai). `write.query` adalah query
  sebagaimana dipanggil: `forceDelete` juga mencapai baris yang di-soft
  delete, kecuali query-nya memakai `withoutTrashed()`, dan `restore` hanya
  baris itu.
  `write.writes(column)` membaca key seperti database membacanya:
  dipangkas spasinya, dengan atau tanpa nama tabel, tanpa membedakan huruf
  besar-kecil (di PostgreSQL juga, tempat `Tenant_ID` yang dikutip adalah
  kolom lain, sehingga guard menolaknya alih-alih melewatkannya), dan path
  JSON menunjuk kolom tempat ia berada (`meta->a.tenant_id` menulis
  `meta`). Guard berjalan di dalam transaksi pemanggil, dan guard yang
  melempar error di sana ikut membatalkannya. `withoutGlobalScopes()`
  tidak mematikan guard, dan query relasi
  (`user.relatedQuery<Post>('posts')`) juga menjalankannya. Penulisan
  instance model (`save`, `update`, `model.increment`) adalah urusan
  observer, sedangkan `DB.table(...)` dan query builder di bawah query
  model (`query.builder.update(...)`) bukan query model: semuanya tidak
  menjalankan guard. Laravel tidak punya padanannya.

## Perbedaan dari Laravel
<!-- sha256:26c33ba7673f -->

Status model mengikuti Eloquent, dicek terhadap Laravel 12 oleh test
konformansi. Perbedaan berikut disengaja:

- **Cast berlaku saat nilai di-set.** Atribut menyimpan apa yang diberikan
  cast (`'5'` yang di-set pada `Cast.integer` disimpan sebagai `5`, `1.5`
  pada `Cast.decimalString(2)` sebagai `"1.50"`), dan itulah yang
  dicantumkan `getDirty()` dan ditulis `save()`; Laravel menyimpan nilai
  apa adanya dan meng-cast-nya saat membaca dan membandingkan.
- **Tanggal dengan offset disimpan sebagai instannya dalam UTC**; Laravel
  menyimpan jam dindingnya dalam offset itu. `Cast.date` menyimpan
  `Y-m-d`, sedangkan Laravel `Y-m-d H:i:s`.
- **Timestamp disimpan sebagai `DateTime`.** `created_at`, `updated_at`,
  `deleted_at`, dan `DateTime` yang di-set pada kolom tanpa cast tanggal
  tetap `DateTime` sampai baris dibaca lagi; Laravel menyimpan teksnya.
- **JSON mempertahankan `1.0`.** Laravel menulis float tanpa pecahan
  sebagai integer (`1.0` menjadi `1`); Daravel menulis `1.0`.
- **String yang berupa teks JSON tetap apa adanya** pada `Cast.json`
  (lihat [Atribut](#atribut)); Laravel meng-encode setiap string.
- **Perubahan tidak dianggap tersimpan bila belum ditulis.** Laravel
  kehilangan perubahan berikut; Daravel menulisnya:
  - nilai yang di-set observer `created`, `updated`, atau `saved` tetap
    dirty, sedangkan `finishSave()` Laravel menyelaraskannya seolah sudah
    disimpan (juga kolom yang dinaikkan `increment()`);
  - save di dalam observer itu membandingkan dengan isi baris, sehingga
    nilai yang dikembalikan ke nilai sebelum save tetap ditulis, dan save
    itu menemukan baris yang key-nya baru diubah;
  - nilai yang di-set pada kolom dan belum disimpan ketika `increment()`
    menaikkannya, atau yang di-set observer `updating` dari increment itu,
    tetap dirty: database menambah isi barisnya (`hits` 1 di baris dan 50 di
    model menjadi 2 dan 51), dan `save()` berikutnya menulis nilai model.
    Laravel menandai kolomnya tersimpan;
  - setelah save yang observer-nya melempar error, save berikutnya menulis
    kolom yang sama lagi, juga nilai yang dikembalikan ke nilai sebelumnya.
    Bila save itu mengubah key, `save()`, `increment()`, `delete()`,
    `refresh()`, atau `fresh()` berikutnya menanyakan ke database key mana
    yang dimiliki baris itu, yang baru atau, sesudah rollback, yang
    sebelumnya; Laravel memakai key sebelumnya dan tidak mengubah baris apa
    pun. Bila tidak ada baris untuk keduanya, `save()`, `increment()`, dan
    soft delete melempar `ModelNotFoundException`, dan bila keduanya punya
    baris, semuanya melempar `StateError`;
  - `Cast.decimal` melihat perubahan di dekat nol (`0.0` ke `1e-16`), dan
    angka tanpa cast dibandingkan dengan semua digitnya, sedangkan teks PHP
    hanya menyimpan 14.
- **`increment()` dan `decrement()`** hanya mencantumkan di `getChanges()`
  kolom yang ditulisnya, men-set `updated_at` pada model, dan menandainya
  tersimpan; Laravel menyinkronkan setiap atribut yang dirty dan menulis
  `updated_at` ke baris saja. Pada model yang belum ada dan tanpa key,
  keduanya melempar `StateError`, sedangkan Laravel akan menaikkan setiap
  baris tabel. Jumlah `Cast.decimalString` disimpan seperti yang ditulis
  cast (`"2.50"`).
- **`replicate()` pada model dengan soft delete** tidak menyalin
  `deleted_at`, sehingga salinannya tidak lahir dalam keadaan terhapus;
  Laravel menyalinnya.

## Padanan Laravel
<!-- sha256:1f892ef64a62 -->

Bagian lain dari Laravel yang ikut didukung, beserta API yang bisa dicari di pub.dev.

| Laravel | Daravel | API | Catatan |
| :-- | :-- | :-- | :-- |
| `php artisan model:show User` | `dartisan model:show User (models listed in bootstrap/models.dart)` | `ModelRegistry` | Tanpa penemuan class: registry-nya eksplisit, seperti migration dan job. |
| `$model->getMorphClass()` | `Relation.morphClassOf(User.definition)` | `Relation.morphClassOf` | Alias morph, atau `ModelDefinition.morphClass` (`App\Models\User` secara default). |
| `->firstOrFail()` | `.firstOrFail()` | `ModelQuery.firstOrFail` |  |
| `User::firstOrCreate / updateOrCreate` | `firstOrCreate / updateOrCreate` | `ModelQuery.updateOrCreate` | Lewat createOrFirst, seperti Laravel 12: create yang bersamaan mengembalikan baris pemenangnya. Setelah orWhere, kondisi query dikelompokkan dulu, (a OR b) AND atribut, juga di updateOrInsert; Laravel membacanya a OR (b AND atribut). |
| `User::createOrFirst($attributes, $values)` | `await User.query().createOrFirst(attributes, values)` | `ModelQuery.createOrFirst` | Di dalam savepoint bila di dalam transaksi. |
| `->with('user:id,name')` | `.with_('user:id,name')` | `ModelQuery.parseWith` | Kolom kunci yang dipakai relasi ditambahkan bila tidak ikut dipilih. |
| `->whereHas('posts.comments', fn) / whereDoesntHave / orWhereHas` | `.whereHas('posts.comments', (q) {...})` | `ModelQuery.orWhereDoesntHave` | Relasi bertingkat menjadi EXISTS bertingkat, seperti di Laravel. |
| `->whereHasMorph('commentable', [Post::class], fn)` | `.whereHasMorph('commentable', [Post.definition], (q, type) {...})` | `ModelQuery.whereHasMorph` |  |
| `->simplePaginate() / cursorPaginate()` | `.simplePaginate() / .cursorPaginate()` | `ModelQuery.cursorPaginate` |  |
| `->withTrashed() / onlyTrashed()` | `.withTrashed() / .onlyTrashed()` | `ModelQuery.withTrashed` |  |
| `withoutGlobalScope('active')` | `withoutGlobalScope('active')` | `ModelQuery.withoutGlobalScope` |  |
| `->withRelationshipAutoloading()` | `.withRelationshipAutoloading()` | `ModelQuery.withRelationshipAutoloading` |  |
| `$model->isDirty() / wasChanged()` | `model.isDirty() / wasChanged()` | `Model.isDirty` |  |
| `$model->getChanges()` | `model.getChanges()` | `Model.getChanges` |  |
| `$model->updateQuietly($attrs) / deleteQuietly()` | `model.updateQuietly(attrs) / deleteQuietly()` | `Model.updateQuietly` |  |
| `User::factory()->count(3)->create()` | `UserFactory().count(3).create()` | `ModelFactory` |  |
| `class DatabaseSeeder extends Seeder` | `final class DatabaseSeeder extends Seeder` | `Seeder` |  |
