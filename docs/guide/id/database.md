<!-- source: database.md -->
<!-- sha256:dc63df90f938 -->
# Database

`DB_CONNECTION` memilih SQLite (`sqlite`, default), PostgreSQL (`pgsql`),
MySQL (`mysql`), atau MariaDB (`mariadb`). MySQL dan MariaDB berasal dari
`package:daravel_mysql`, yang didaftarkan proyek baru di
`bootstrap/app.dart`:

```dart
Application.configure(basePath: '.')
    .withDatabaseDriver('mysql', MySqlDriver.fromConfig)
    .withDatabaseDriver('mariadb', MySqlDriver.fromConfig)
```

SQLite dan PostgreSQL untuk saat ini sudah tertanam. Lihat [Driver dan
koneksi](#driver-dan-koneksi) untuk paket driver dan untuk memakai beberapa
database sekaligus.

Di MySQL, hasil query terbaca seperti di Laravel: `TINYINT(1)` dan `BIT`
sebagai angka isinya, `DECIMAL` dan `JSON` sebagai string, tanggal sebagai
`Y-m-d H:i:s` dengan digit detik sebanyak yang dimiliki kolomnya. Hanya
`FLOAT` presisi tunggal yang berbeda, dalam query dengan binding: ia terbaca
sebagai angka yang benar-benar disimpannya, `1.100000023841858` untuk `1.1`,
yang oleh PHP dibulatkan menjadi enam digit. Dengan angka itu
`cursorPaginate` dan `db:transfer` tidak kehilangan apa pun; pakai `DOUBLE`
atau `DECIMAL` untuk angka yang ditampilkan.

Ekspresi atas `BIT` (`MAX(flags)`, `COALESCE(flags, other)`) juga terbaca
sebagai angkanya, meskipun server mengirim banyak di antaranya sebagai digit dan
tetap menyebutnya `BIT`. Bila digit itu bisa juga berupa bit, tidak ada yang
membedakannya: angka satu digit dari `BIT` sepanjang 6 sampai 8 bit, angka dua
digit dari 14 sampai 16 bit, dan seterusnya. Di situ `COALESCE`, `IFNULL`,
`GREATEST`, `LEAST`, dan `ANY_VALUE` di MySQL membaca 5 sebagai 53, dan
`UNION ALL` serta fungsi window di MariaDB membaca 53 sebagai 5. Tambahkan nol
agar server mengirim angka: `COALESCE(flags, other) + 0`, `MAX(flags + 0)`. Di
MySQL lakukan itu untuk setiap `IF` dan `CASE` atas `BIT`, yang membuat teks
dari bitnya.

`BIGINT UNSIGNED` atau `BIT(64)` mulai dari 2^63 tidak muat dalam `int` dan
terbaca sebagai `BigInt`. Di JSON ia menjadi teks, `"18446744073709551615"`,
seperti di Laravel, karena PHP menyimpannya sebagai string. Dalam binding, setiap
`BigInt` yang muat dalam `BIGINT`, signed atau tidak, adalah angka, seperti
`int`. Bind `'$number'` bila yang dimaksud adalah teks:

- untuk membandingkannya dengan kolom teks atau JSON path
  (`where('data->ref', ...)`), karena MySQL membulatkan teks dan angka saat
  membandingkan keduanya;
- untuk menyimpannya sebagai teks di JSON path,
  `update({'data->ref': '$number'})`;
- untuk kolom JSON secara utuh di MySQL, yang menolak angka;
- untuk nama anggota `ENUM` atau `SET`: angka berarti urutan anggota di `ENUM`,
  dan bit para anggota di `SET`.

Zona waktu session adalah UTC kecuali `DB_TIMEZONE` di-set
(sampai 1.28.0 mengikuti server): lihat
[Zona waktu session](#zona-waktu-session) untuk akibatnya pada kolom
`TIMESTAMP`, pada aplikasi Laravel di database yang sama, dan pada upgrade.
MySQL 8.4 dan MariaDB 11 dijalankan di CI pada setiap commit.
Setiap query dibangun oleh grammar dengan nilai terikat (parameter binding);
identifier selalu dikutip. Driver berbicara dengan protokol wire melalui
mysql_dart 4.0.1, yang sejak 1.29.0 dibawa `daravel_mysql` di dalam kodenya
sendiri alih-alih bergantung pada `package:mysql_dart`: lihat
[Error query](#error-query) untuk kelas exception yang berubah karenanya.

Laravel mengatur `sql_mode` pada setiap koneksi MySQL berdasarkan key
`'strict'` koneksinya (`true` di `config/database.php` bawaannya). Daravel
membiarkan mode dari server kecuali diatur: `DB_STRICT=true` memasang mode
strict yang dipasang Laravel, `DB_STRICT=false` memasang
`NO_ENGINE_SUBSTITUTION` seperti Laravel dengan `'strict' => false`
(`INSERT` tanpa nilai untuk kolom `NOT NULL` lalu menyimpan `''` atau `0`
alih-alih gagal), dan `DB_SQL_MODES` memasang daftar mode yang eksplisit.
Samakan dengan aplikasi Laravel yang memakai database yang sama.
`DB_ISOLATION_LEVEL` mengatur isolation level transaksi.

Statement lain yang dibutuhkan session, yang di Laravel ditaruh di
`'options' => [PDO::MYSQL_ATTR_INIT_COMMAND => ...]`, masuk ke
`DB_INIT_COMMANDS`: statement yang dipisahkan `;`, dijalankan berurutan
pada setiap koneksi yang dibuka pool, setelah zona waktu session, lock
wait, isolation level, dan `sql_mode`:

```dotenv
DB_INIT_COMMANDS="SET SESSION group_concat_max_len = 1000000; SET SESSION sql_safe_updates = 1"
```

Koneksi yang ditambahkan dengan `withDatabaseConnection` menerimanya di
options sebagai list, `options: {'init_commands': ['SET ...', 'SET ...']}`,
dan di situ sebuah statement boleh berisi `;`; `DB_URL` menerimanya dalam
bentuk URL-encoded, sebagai `?init_commands=`. `time_zone` atau
`innodb_lock_wait_timeout` yang di-set olehnya menang atas setting driver
(lihat [Zona waktu session](#zona-waktu-session) dan
[Statement timeout](#statement-timeout-di-mysql-dan-mariadb)). Pada mode
`server` (default), statement timeout dari `DB_QUERY_TIMEOUT`
(`max_execution_time` di MySQL, `max_statement_time` di MariaDB) dipasang
setelahnya dan menggantikan nilai darinya: atur lewat `DB_QUERY_TIMEOUT`.
Di kode, `MySqlDriver(initCommands: [...], onConnectionOpen: ...)`
melakukan hal yang sama, dengan `onConnectionOpen` paling akhir. Koneksi
yang diterima `onConnectionOpen` adalah `MySQLConnection` milik client itu
sendiri, yang tidak diekspor: biarkan parameter callback tanpa tipe
(`(connection) async { ... }`).

Pengaturan yang dipasang Daravel pada koneksi (`sql_mode`, isolation
level, timeout statement dan lock, `search_path`) dipasang saat pool membuka
koneksi itu, dan lagi setelah reset, sama untuk setiap request yang
meminjamnya. Nasib `SET` yang dijalankan aplikasi sendiri bergantung pada
client-nya:

- **MySQL dan MariaDB**: tetap menempel pada koneksi pool itu, yang tidak
  di-reset oleh pool: request berikutnya yang meminjamnya mendapat nilai
  tersebut.
- **PostgreSQL**: pool me-reset koneksi (`DISCARD ALL`, lalu pengaturan di
  atas) sebelum dipakai pihak lain, jika sebuah statement mungkin
  meninggalkan sesuatu di sesi: `SET`, `LISTEN`, `PREPARE`, tabel sementara,
  atau advisory lock milik sesi. Client milik Daravel, yang menjadi default,
  melakukannya juga setelah `CALL`, dan setelah `CALL` atau `DO` yang gagal.
- **PostgreSQL dengan `DB_PGSQL_CLIENT=package`**: sama, tetapi tidak setelah
  `CALL`: apa yang diatur atau dikunci sebuah procedure tetap menempel pada
  koneksinya.

Tidak ada client yang melihat apa yang diatur oleh function yang dipanggil
sebuah `SELECT`. Jadi jangan mengandalkan keduanya: batasi pengaturan ke
transaksi (`SET LOCAL` di PostgreSQL di dalam `DB.transaction`), atau, di
MySQL, pasang di setiap koneksi dengan `DB_INIT_COMMANDS` atau
`onConnectionOpen`.

MySQL dan MariaDB tidak punya `SET LOCAL` yang berakhir bersama transaksi,
dan rollback tidak membatalkan sebuah `SET`. Untuk pengaturan yang
menentukan penulisan mana yang diperiksa server (`foreign_key_checks`,
`unique_checks`, `check_constraint_checks`, `sql_mode`), driver yang
mengurusnya: jika sebuah `DB.transaction` mengubah salah satunya, koneksinya
ditutup di akhir, baik transaksi itu commit, gagal, melewati timeout, maupun
dibatalkan, dan query berikutnya mendapat koneksi lain dengan pengaturan
biasa. `USE` ke database lain di dalam `DB.transaction` berakhir bersamanya
dengan cara yang sama. Pengaturan yang diubah di dalam stored procedure atau
lewat `PREPARE` dan `EXECUTE` tidak terlihat oleh driver: kembalikan sendiri.

```dart
await DB.transaction(() async {
  await DB.statement('SET FOREIGN_KEY_CHECKS = 0');
  await DB.table('categories').insert(rows); // Parents may come later.
});
```

Server tidak memeriksa belakangan apa yang ditulis selama itu, dan `SET` di
luar `DB.transaction` tetap menempel pada koneksinya seperti sebelumnya,
kecuali `time_zone` (lihat [Zona waktu session](#zona-waktu-session)).

`USE` di luar `DB.transaction` hanya berlaku untuk satu koneksi pool itu, dan
bisa hilang kapan saja: query berikutnya bisa mendapat koneksi lain, dan pool
menutup koneksi yang sudah tua, yang terputus, atau yang menjalankan `SET` atau
skrip yang menyebut `time_zone`, walaupun hanya untuk membacanya atau di dalam
komentar. Request lain juga bisa mendapat koneksi itu. Jangan mengandalkannya:
sebut database-nya di dalam query (`other.table`), atau buat konfigurasi koneksi
sendiri untuknya.

### Zona waktu session
<!-- sha256:1a1519706a0e -->

Daravel menulis dan membaca setiap tanggal sebagai UTC. MySQL dan MariaDB
mengonversi `TIMESTAMP` dari zona waktu session ke UTC saat menyimpannya dan
mengembalikannya saat membacanya; `DATETIME` disimpan apa adanya. Agar
`TIMESTAMP` menyimpan waktu yang ditulis Daravel, setiap koneksi men-set
zona waktu session-nya ke `+00:00`, apa pun zona server itu sendiri.
`DB_TIMEZONE` meminta zona lain: sebuah offset (`+07:00`), zona yang dikenal
server lewat namanya (`Asia/Jakarta`), atau `SYSTEM` untuk zona host server
(yang bukan `default-time-zone` server bila itu di-set).

Pada session yang bukan UTC, setiap `TIMESTAMP` yang ditulis Daravel
tersimpan bergeser sebesar offset session: tujuh jam sebelum waktu
sebenarnya pada UTC+07:00. Daravel membaca kembali baris yang ditulisnya
tanpa perubahan, jadi tidak ada yang tampak salah sampai pihak lain
membacanya: client dengan zona waktu session lain, sebuah laporan, atau
server yang dipindah ke zona lain. `TIMESTAMP` yang diisi server sendiri
(`CURRENT_TIMESTAMP`) menyimpan waktu sebenarnya, dan Daravel membacanya
bergeser sebesar offset itu.

Query yang men-set `time_zone` sendiri melakukannya hanya untuk
`DB.transaction`-nya, atau untuk skrip `DB.unprepared`-nya. Setelah itu
koneksinya ditutup dan tidak kembali ke pool, jadi request lain tidak
mendapat zona itu. Di luar keduanya, `SET` semacam itu tidak berpengaruh pada
query berikutnya, dan log menyebutnya satu kali.

`dartisan doctor` menampilkan session yang bukan UTC sebagai notice, apa pun
nilai `DB_TIMEZONE`. Driver menulis peringatan ke standard error, sekali
saat pool-nya dibuka, untuk session yang bukan UTC padahal `DB_TIMEZONE`
tidak di-set: entri `initCommands` yang men-set `time_zone` berjalan setelah
setting driver sendiri dan menang. Keduanya membaca offset pada saat itu: di
zona dengan daylight saving time, session bisa berada di UTC pada musim
dingin dan bergeser satu jam pada musim panas.

Aplikasi Laravel yang berbagi database menyimpan waktu `TIMESTAMP` yang sama
dengan Daravel bila `'timezone'` pada koneksinya sesuai dengan
`app.timezone`: `'timezone' => '+00:00'` untuk nilai default `UTC`. Tanpa
key itu session Laravel mengikuti server. Pada server UTC hasilnya sama.
Pada server di zona lain, aplikasi Laravel dengan `app.timezone` `UTC`
menyimpan setiap `TIMESTAMP` bergeser sebesar offset server, sedangkan
Daravel menyimpan waktu sebenarnya: keduanya lalu saling membaca
`created_at`, dan `expires_at` access token yang dipakai bersama, bergeser
sebesar offset itu. Beri koneksi Laravel key `'timezone'`, atau set
`DB_TIMEZONE` di sini ke zona session Laravel itu (jawaban `SELECT
@@session.time_zone` baginya) sampai key itu ada. Dengan `app.timezone` sama
dengan zona server, Laravel juga menyimpan waktu sebenarnya. `DATETIME`
menyimpan apa yang ditulis masing-masing aplikasi, jadi keduanya hanya
sepakat bila `app.timezone` adalah `UTC`.

**Upgrade dari 1.27 atau lebih lama.** Sampai 1.28.0 session mengikuti
server bila `DB_TIMEZONE` tidak di-set. Bila `DB_TIMEZONE` di-set, atau zona
server adalah UTC, tidak ada yang berubah. Pada server di zona lain (sering
kali `SYSTEM`, zona jam host; driver 1.27 memperingatkannya saat pool
dibuka, dan `dartisan doctor` menampilkannya) nilai `TIMESTAMP` yang sudah
ditulis tersimpan bergeser sebesar offset server. Mulai 1.28.0 nilai baru
menyimpan waktu sebenarnya dan nilai lama terbaca bergeser, kecuali Anda
memilih lebih dulu:

- Pertahankan session seperti sebelumnya: set `DB_TIMEZONE` ke jawaban
  `SELECT @@session.time_zone` untuk user database aplikasi pada koneksi
  yang tidak men-set zona waktu sendiri (`SYSTEM`, sebuah offset, atau nama
  zona). Tidak ada yang berpindah, dan baris tetap bergeser sebesar offset.
- Atau koreksi barisnya dan pakai default baru.

Mengoreksinya adalah migrasi data yang direncanakan tabel demi tabel, saat
setiap aplikasi yang menulis ke database dihentikan, setelah backup dan uji
coba pada salinan, sebelum aplikasi dijalankan di 1.28.0. Konversinya
sendiri, untuk kolom `TIMESTAMP` yang ditulis aplikasi:

```sql
SET time_zone = '+00:00';
UPDATE orders
SET created_at = CONVERT_TZ(created_at, '+00:00', '+07:00'),
    updated_at = CONVERT_TZ(updated_at, '+00:00', '+07:00');
```

Argumen terakhir adalah zona waktu session sebelumnya: offset-nya, atau,
untuk zona dengan daylight saving time, namanya (`'Europe/Berlin'`), karena
pergeserannya berbeda per musim; tanggal pada jam yang dilompati zona
seperti itu di musim semi tidak bisa dipulihkan dengan tepat. Sebelum
menjalankannya pada sebuah tabel:

- `CONVERT_TZ` menjawab `NULL` untuk nama zona selama tabel time zone di
  server belum dimuat, dan untuk tanggal nol (`0000-00-00 00:00:00`).
  `UPDATE` akan menyimpan `NULL` itu di kolom nullable; di kolom `NOT NULL`
  statement itu gagal, menyimpan tanggal nol, atau menyimpan waktu koreksi,
  tergantung setting server. `SELECT COUNT(*) FROM orders WHERE created_at
  IS NOT NULL AND CONVERT_TZ(created_at, '+00:00', '+07:00') IS NULL` harus
  menjawab `0`, untuk setiap kolom yang dikoreksi.
- Statement itu menggeser setiap nilai yang dikonversinya. Nilai yang sudah
  menyimpan waktu sebenarnya tidak boleh dikonversi: nilai yang diisi server
  (`CURRENT_TIMESTAMP`, default kolom), dan nilai yang ditulis aplikasi yang
  session-nya sesuai dengan tanggalnya (aplikasi Laravel dengan
  `app.timezone` sama dengan zona server). Bila satu baris memuat kedua
  jenis, konversi tiap kolom dalam statement tersendiri, dengan `WHERE`-nya
  sendiri.
- Kolom yang dideklarasikan `ON UPDATE CURRENT_TIMESTAMP`, baik `TIMESTAMP`
  maupun `DATETIME`, yang tidak di-set oleh sebuah statement ditimpa dengan
  waktu koreksi: set kolom itu ke dirinya sendiri di setiap statement
  (`synced_at = synced_at`). Baca `SHOW CREATE TABLE` untuk setiap tabel:
  kolom `TIMESTAMP` pertama pada tabel yang dibuat saat
  `explicit_defaults_for_timestamp` mati adalah kolom seperti itu tanpa
  pernah dideklarasikan, dan tetap begitu setelah server di-upgrade.

`DATETIME` yang ditulis aplikasi tidak pernah bergeser dan tidak dikoreksi.
`DATETIME` yang diisi server (`DEFAULT CURRENT_TIMESTAMP`, `NOW()`)
menyimpan waktu lokal session: setelah perubahan, nilai barunya UTC
sedangkan nilai lama tidak, jadi nilai lama dikonversi ke arah sebaliknya,
`CONVERT_TZ(col, '+07:00', '+00:00')`; di zona dengan daylight saving time,
jam yang berulang di musim gugur tidak bisa dibedakan.

### Berbagi database dengan aplikasi Laravel yang tidak di UTC
<!-- sha256:dc0bf050be1f -->

Aplikasi Laravel yang `app.timezone`-nya bukan `UTC` (misalnya
`Asia/Makassar`, delapan jam di timur) menulis setiap tanggal sebagai jam
dinding zona itu. Isi sebuah kolom lalu bergantung pada tipenya:

| Kolom | Isinya | Di Daravel |
| :-- | :-- | :-- |
| `TIMESTAMP` (MySQL, MariaDB), `timestamptz` (PostgreSQL) | Sebuah instan: server mengonversinya dari dan ke zona waktu session. | `Cast.dateTime`. Laravel menyimpan instan yang sebenarnya bila `'timezone'` koneksinya sama dengan `app.timezone`-nya ([Zona waktu session](#zona-waktu-session)). |
| `DATETIME`, `DATE` (MySQL, MariaDB, SQLite), `timestamp`, `date` (PostgreSQL) | Teks seperti ditulis, tanpa zona: jam dinding `app.timezone`. | `Cast.dateTimeIn('Asia/Makassar')`, `Cast.dateIn('Asia/Makassar')`. |
| `TIME` | Jam dalam sehari, tanpa tanggal. | String: tanpa tanggal, tidak ada offset yang berlaku. |

`Cast.dateTimeIn(zone)` menulis `DateTime` sebagai `Y-m-d H:i:s` pada jam
dinding zona IANA itu, lengkap dengan daylight saving time-nya, dan membaca
teks tanpa zona di zona itu: atributnya adalah instannya, dalam UTC, seperti
`Cast.dateTime`. `Cast.dateIn(zone)` menulis tanggal di zona itu dan membaca
tanggal sebagai instan awal harinya di sana (`2026-01-15` di `Asia/Makassar`
adalah `2026-01-14T16:00:00Z`). Nama zona yang tidak dikenal melempar error
saat definisi model dibuat.

```dart
static final ModelDefinition<Booking> definition = ModelDefinition<Booking>(
  table: 'bookings',
  factory: Booking.new,
  casts: {
    'starts_at': Cast.dateTimeIn('Asia/Makassar'), // DATETIME
    'day': Cast.dateIn('Asia/Makassar'), // DATE
    'paid_at': Cast.dateTime, // TIMESTAMP
    'created_at': Cast.dateTime,
    'updated_at': Cast.dateTime,
  },
);
```

`timestamps()` dari Laravel membuat kolom `TIMESTAMP` di MySQL dan MariaDB,
tetapi `timestamp without time zone` di PostgreSQL dan `datetime` di SQLite,
yang tidak menyimpan zona. Bila `created_at`,
`updated_at`, atau `deleted_at` tidak menyimpan zona, cast juga dengan
`Cast.dateTimeIn`: menyimpan model, `increment`, `update` pada query,
`delete` (soft), dan `restore` lalu mengisinya dengan jam dinding zona itu.

Waktu yang muncul dua kali di zona itu, pada jam saat jam dimundurkan,
dibaca seperti PHP dan Carbon membacanya: offset yang berlaku pada jam
dinding itu bila dibaca sebagai UTC, yaitu kemunculan pertama di barat UTC
(`01:30` di New York pada 1 November 2026 adalah `01:30 EDT`) dan kemunculan
kedua di UTC atau di timurnya (`02:30` di Berlin pada 25 Oktober 2026 adalah
`02:30 CET`). Waktu yang dilewati saat jam dimajukan bergeser maju sebesar
celahnya, seperti di PHP: `02:30` di New York pada 8 Maret 2026 adalah
`03:30 EDT`, dan begitulah string berisi waktu itu disimpan. Pada jam yang
berulang, dua instan punya jam dinding yang sama: bila ditulis ke kolom
tanpa zona, salah satunya terbaca kembali sebagai yang lain. Di barat UTC
instan kedua terbaca sebagai yang pertama, satu jam lebih awal; di UTC atau
di timurnya instan pertama terbaca sebagai yang kedua, satu jam lebih
lambat (di Berlin, `00:30Z` pada 25 Oktober 2026 ditulis sebagai `02:30`
dan terbaca kembali sebagai `01:30Z`). Itu berlaku untuk aplikasi apa pun
yang menyimpan jam dinding.

Data zona yang dipakai Daravel (`package:timezone`) berakhir di 2037.
Setelah itu zona dengan daylight saving time tetap di waktu standarnya,
sedangkan PHP melanjutkan aturan zona itu: tanggal musim panas setelah 2037
(di New York, Berlin, Sydney) ditulis dan dibaca satu jam berbeda dari yang
ditulis dan dibaca aplikasi Laravel. Zona tanpa daylight saving time,
seperti `Asia/Makassar`, tidak terpengaruh. `DateTime` yang jam dindingnya
di zona itu berada di luar tahun 1 sampai 9999 melempar error saat ditulis,
dan teks seperti itu terbaca sebagai `null`.

Yang tidak berubah:

- Zona waktu session tetap UTC, sehingga kolom `TIMESTAMP` tetap menyimpan
  instan.
- `DateTime` yang di-bind ke query (`where`, `insert`,
  `ModelQuery.update`, SQL mentah) tetap dikirim dalam UTC, dan cast tidak
  berlaku di sana. Untuk membandingkan dengan atau menulis kolom jam
  dinding, bind apa yang ditulis cast:
  `where('starts_at', '>=', Cast.dateTimeIn('Asia/Makassar').set(from))`,
  dan untuk `whereDate`, `Cast.dateIn('Asia/Makassar').set(day)`. Shortcut
  yang membandingkan dengan waktu sekarang (`wherePast`, `whereToday`,
  `whereBeforeToday`, dan lainnya) memakai sekarang dan hari ini dalam UTC,
  yang bukan tanggal zona itu selama sebagian hari: bandingkan dengan nilai
  dari cast (`where('starts_at', '<', cast.set(Clock.now()))`).
- `Model.toJson` tetap menulis instannya (`2026-01-15T01:00:00.000000Z`).
  Untuk menulis jam dindingnya, seperti cast `datetime:Y-m-d H:i:s` dari
  Laravel di aplikasi itu, beri cast format `date()` PHP:
  `Cast.dateTimeIn('Asia/Makassar', format: 'Y-m-d H:i:s')` menulis
  `2026-01-15 09:00:00`, dan token zonanya (`e`, `T`, `P`, `c`) menjelaskan
  zona itu (`Asia/Makassar`, `WITA`, `+08:00`).
- `Cast.dateTime` dan `Cast.date` tetap di UTC. Tidak ada zona untuk seluruh
  koneksi: cast tidak bisa membedakan `DATETIME` dari `TIMESTAMP`, dan
  `created_at` sebuah model Daravel biasanya `TIMESTAMP` yang di-cast dengan
  `Cast.dateTime`, yang harus tetap berupa instan.

`dartisan model:sync` memberi kolom yang di-cast dengan `Cast.dateTimeIn`
atau `Cast.dateIn` accessor `DateTime`, dan membiarkan map `casts:` seperti
ditulis.

`infinity` dan `-infinity` PostgreSQL, di kolom `date`, `timestamp`, atau
`timestamptz`, bukan tanggal yang bisa disimpan `DateTime`. Baris hasil query
memberikannya sebagai teks, `'infinity'`, seperti PDO, juga di dalam array di
samping `DateTime` lainnya. Hal yang sama berlaku untuk tanggal setelah
September 275760, batas akhir `DateTime` (`'5874897-01-01'`). Cast tanggal
melempar `FormatException` untuk nilai itu, seperti Carbon di Laravel, dan
begitu juga `toJson` model tersebut. Untuk kolom yang berisi nilai itu, jangan
pakai cast tanggal, atau tentukan artinya bagi aplikasi:

```dart
// Tidak pernah berakhir: null.
'ends_at': Cast.custom<Object>(
  get: (raw) => raw == 'infinity' ? null : Cast.dateTime.get(raw),
  set: Cast.dateTime.set,
),
```

`daterange`, `tsrange`, atau `tstzrange` dengan batas seperti itu dibaca sebagai
teks seluruh range (`'[2024-01-01,infinity)'`), yang bisa ditulis kembali apa
adanya. Range lainnya, juga yang terbuka (`[2024-01-01,)`), adalah `DateRange`
atau `DateTimeRange` dari `package:postgres`.

## Driver dan koneksi
<!-- sha256:a77351d17c7b -->

Setiap client database adalah sebuah paket. MySQL dan MariaDB sudah bekerja
dengan cara ini. Untuk SQLite (`daravel_sqlite`) dan PostgreSQL
(`daravel_postgres`), paketnya meng-export ulang driver yang masih
tertanam, jadi menambahkannya tidak mengubah apa pun saat ini. Di rilis minor
1.x mendatang, `package:daravel` berhenti bergantung pada client database
mana pun, dan driver hanya ada di paket-paket ini; rilis itu menyebutkannya
di catatan upgrade-nya. Proyek yang sudah bergantung pada paket
driver-nya lalu bisa upgrade tanpa perubahan, dan tidak lagi mem-build atau
menyertakan client yang tidak dipakainya.

`dartisan db:install` menambahkan paket driver, mendaftarkannya, dan
mendokumentasikan pengaturannya:

```bash
dart run bin/dartisan.dart db:install pgsql     # atau sqlite, mysql, mariadb
```

| Yang diubah | Dengan |
| :-- | :-- |
| `pubspec.yaml` | `daravel_postgres: ^<version>` (lalu `dart pub get`; `--no-get` melewatinya) |
| `bootstrap/app.dart` | import dan `.withPostgres()` (atau `.withSqlite()`) setelah `Application.configure(...)`; MySQL dan MariaDB masuk ke `bootstrap/database.dart` bila proyek memiliki file itu |
| `.env.example` | blok berkomentar dengan key `DB_*` dari driver; untuk PostgreSQL juga catatan bahwa `DB_POOL_SIZE` yang kosong disesuaikan untuk isolate bila `APP_ISOLATES` bernilai `auto` atau tidak diisi, dan 10 per isolate dengan angka ([Operasional](operations.md#koneksi-database)) |

Menjalankannya lagi tidak mengubah apa pun.

### SQLite atau PostgreSQL
<!-- sha256:5255de80dcab -->

SQLite untuk development, test, dan deployment dengan satu isolate.
PostgreSQL (atau MySQL dan MariaDB) untuk production dengan `APP_ISOLATES`
lebih dari 1.

SQLite tetap bekerja dengan beberapa isolate: setiap isolate membuka file
yang sama dalam mode WAL dan menunggu sampai 5 detik (`busy_timeout`) untuk
write lock dari isolate lain. Namun pemanggilan SQLite bersifat sinkron,
sehingga selama sebuah worker menunggu lock itu, seluruh event loop-nya ikut
menunggu, begitu pula setiap request di worker tersebut. Penulisan
diserialkan di seluruh server: `DB.transaction` dimulai dengan
`BEGIN IMMEDIATE` dan langsung mengambil write lock, sehingga transaksi yang
membaca lalu menulis tidak pernah ditolak karena isolate lain menulis di
antaranya, dan lock yang masih sibuk setelah masa tunggu melempar error yang
di-retry oleh `attempts:`. Di dalam satu isolate, query di luar transaksi
menunggu transaksi itu selesai, juga paling lama 5 detik (`busy_timeout` di
options koneksi, dalam milidetik, mengubah kedua masa tunggu). `serve` mencatat warning saat menjalankan
beberapa isolate di atas file SQLite, dan `dartisan doctor` memberi
catatan; lihat [Operasional](operations.md) untuk menghitung koneksi
PostgreSQL.

### Mengganti database default
<!-- sha256:fe5925536142 -->

Model, query, dan migrasi tidak bergantung pada driver. Untuk memindahkan
aplikasi dari SQLite ke PostgreSQL:

1. `dartisan db:install pgsql`.
2. Di `.env`: `DB_CONNECTION=pgsql` serta `DB_HOST`, `DB_PORT`,
   `DB_DATABASE`, `DB_USERNAME`, `DB_PASSWORD`.
3. `dartisan migrate`, atau salin data yang ada dengan `db:transfer` (di
   bawah), yang lebih dulu memigrasi database baru.

Sejak 1.29 koneksi `pgsql` (beserta alias-nya `postgres`, `postgresql`),
`mysql` atau `mariadb` yang database-nya `:memory:` ditolak saat dibuka:
sebuah `ConfigException` menyebut nama koneksinya, dan driver-nya (juga
yang didaftarkan dengan `withDatabaseDriver`) tidak dibuat, sehingga tidak
ada server yang dihubungi. `:memory:` milik SQLite, dan merupakan database
yang diatur `testEnv()` untuk test
([Testing](testing.md#aplikasi-untuk-test)); tanpa penolakan ini,
`DB_CONNECTION=pgsql` yang tetap memakainya akan mencapai server yang
disebut `.env`.

### URL database
<!-- sha256:bba11afecbf3 -->

`DB_URL` menetapkan database dengan satu nilai, seperti di Laravel 12,
sehingga `.env` yang memakainya bekerja untuk kedua framework:

```dotenv
DB_CONNECTION=pgsql
DB_URL=postgres://app:secret@db.internal:5432/shop?sslmode=require
```

Nilainya digabung seperti cara `ConfigurationUrlParser` dari Laravel
menggabungkannya, dan test Daravel membandingkan hasilnya dengan hasil
Laravel sendiri:

- Scheme menentukan driver: `postgres` dan `postgresql` berarti `pgsql`,
  `mysql2` berarti `mysql`, dan `sqlite3` berarti `sqlite`.
- Host, port, user, password, dan database yang ada di URL menggantikan
  nilai `DB_*`. Bagian yang tidak disebut mempertahankannya (`DB_PORT`,
  `DB_DATABASE`, ...). User tanpa password (`app@db`) mempertahankan
  `DB_PASSWORD`, seperti di Laravel; `app:@db` menetapkan password kosong.
  User dan password di-decode dari URL, jadi tulis `@` sebagai `%40`. URL
  yang rusak menghentikan boot dengan galat yang menampilkannya dengan
  password disamarkan.
- Query string menambahkan opsi (`sslmode`, `charset`, `timezone`, ...);
  `true`, `false`, `null`, dan angka dibaca sesuai tipenya.

Seperti di Laravel, `DB_URL` berlaku untuk setiap koneksi bawaan, dan
`DB_CONNECTION` memilih mana yang dipakai.

### Database di mesin yang sama
<!-- sha256:ef5917326c42 -->

Server database yang berada satu mesin dengan aplikasi bisa dihubungi lewat
Unix socket-nya, dan itu lebih ringan daripada TCP ke `127.0.0.1`: tidak ada
paket yang dibuat lalu dibongkar lagi. Pekerjaan database dan Daravel sendiri
tetap sama. Dalam pengukuran kami, request dengan satu sampai tiga statement
pendek memakai CPU aplikasi 5 sampai 10 % lebih sedikit, baik di PostgreSQL
maupun MySQL. Untuk request yang masing-masing menambahkan satu baris (satu
isolate dengan pool berisi 20 koneksi, 64 request bersamaan, dua core untuk
database, datanya di disk), socket melayani 8 % lebih banyak request per detik di
PostgreSQL 16 dan MySQL 8.4, dan 10 % lebih banyak di MariaDB 11.8. Itu hasil di
satu mesin, bukan janji untuk aplikasi Anda.
[Kapan pool berisi 20 koneksi menguntungkan](operations.md#kapan-pool-berisi-20-koneksi-menguntungkan)
adalah pertanyaan tersendiri.

```dotenv
# PostgreSQL: direktori socket-nya, atau file di dalamnya
DB_HOST=/var/run/postgresql

# MySQL dan MariaDB: file-nya, seperti di Laravel. DB_HOST diabaikan.
DB_SOCKET=/var/run/mysqld/mysqld.sock
```

`dartisan doctor` menyebutkan setting-nya kalau menemukan server seperti itu
yang masih dihubungi lewat TCP. Sebelum menggantinya, perhatikan:

- **Cara login-nya bisa berbeda.** PostgreSQL punya baris tersendiri untuk
  socket di `pg_hba.conf` (`local`), dan sering kali isinya `peer`: role-nya
  adalah user sistem yang menjalankan aplikasi, tanpa password. Bagi MySQL
  koneksinya datang dari `localhost`, jadi yang dibutuhkan adalah akun
  `'app'@'localhost'`, bukan `'app'@'127.0.0.1'`.
- **User yang menjalankan aplikasi harus punya akses** ke file itu dan
  direktorinya. Kalau koneksi gagal, pesan galatnya menyebutkan path-nya.
- **Tanpa TLS.** Tidak ada data yang keluar dari mesin. Hapus `DB_SSLMODE`:
  PostgreSQL tidak punya TLS di socket, sehingga koneksinya akan gagal. MySQL
  dan MariaDB akan mengenkripsi, tetapi tidak memeriksa sertifikatnya, dengan
  `verify-full` sekalipun.
- **`DB_URL`** yang memuat host mengalahkan `DB_HOST`. Kosongkan host-nya
  (`postgres://app:secret@/shop`), atau pakai setting satu per satu. Untuk
  MySQL, `?unix_socket=/path` sama artinya dengan `DB_SOCKET`, dan keduanya
  mengalahkan host di URL: `DB_SOCKET` yang tertinggal di `.env` membuat koneksi
  lewat socket itu.
- **Di container**, socket adalah file di dalam container database. Aplikasi
  baru bisa memakainya lewat volume yang di-mount oleh keduanya.

Di Linux, koneksi ini juga dibawa oleh
[core milik Daravel sendiri](deployment.md#core-milik-daravel-sendiri); di
sistem lain oleh `dart:io`.

### TLS ke server database
<!-- sha256:a9d529e9d5e9 -->

`DB_SSLMODE` (atau `?sslmode=` di `DB_URL`) mengatur TLS untuk PostgreSQL
dan MySQL/MariaDB, dengan nama-nama libpq:

| `DB_SSLMODE` | PostgreSQL | MySQL dan MariaDB |
| :-- | :-- | :-- |
| `disable` (MySQL: `DISABLED`) | tanpa TLS | tanpa TLS |
| `require` (MySQL: `REQUIRED`, `PREFERRED`) | TLS, sertifikat tidak diperiksa | TLS, sertifikat tidak diperiksa, kecuali CA diberikan |
| `verify-full`, `verify-ca` (MySQL: `VERIFY_IDENTITY`, `VERIFY_CA`) | TLS, sertifikat dan nama host diperiksa (`verify-ca` juga, dengan peringatan) | TLS, sertifikat dan nama host diperiksa |
| tidak diisi | tanpa TLS; dengan CA, seperti `verify-full` | tanpa TLS; dengan CA, seperti `verify-full` |
| `prefer`, `allow` | tanpa TLS, dengan peringatan saat koneksi pertama dibuka | seperti `require` |
| nilai lain | ditolak, dengan menyebut keenam mode (`required` dulu berarti tanpa TLS): saat boot untuk koneksi default, saat pertama dipakai untuk koneksi lain | di `DB_SSLMODE`, berawalan `verify`: seperti `verify-full`; selain itu seperti `require`; keduanya dengan peringatan. Di `DB_URL`: ditolak |

Mode dibaca tanpa membedakan huruf besar/kecil, dengan `-` atau `_` (`REQUIRE`, `verify_full`).
Hanya `DB_SSLMODE` yang jatuh ke nilai lain dengan peringatan di MySQL:
`sslmode` di `DB_URL` yang bukan salah satu dari `disable`, `disabled`,
`allow`, `prefer`, `preferred`, `require`, `required`, `verify-ca`,
`verify-full`, `verifyfull`, atau `verify-identity` ditolak saat boot,
untuk setiap driver.

`require` mengenkripsi lalu lintas tetapi tidak menghentikan penyerang
aktif: siapa pun di antara aplikasi dan server bisa menyodorkan
sertifikatnya sendiri lalu membaca password dan data. Pakai `verify-full`
di produksi.

PostgreSQL mengambil CA yang menandatangani sertifikat server dari
`DB_SSLROOTCERT` (`?sslrootcert=` di `DB_URL`), serta sertifikat client dari
`DB_SSLCERT` dengan key-nya di `DB_SSLKEY`, nama yang diteruskan
`PostgresConnector` Laravel ke libpq; file yang tidak bisa dibaca membuat
koneksi gagal dengan error yang menyebut nama pengaturannya. CA tanpa
`DB_SSLMODE` berarti server diverifikasi (`verify-full`); sampai 1.31
koneksinya saat itu tetap tanpa TLS. `require`
bersama `DB_SSLROOTCERT` ditolak: libpq memeriksa rantai sertifikat untuk
pasangan itu (seperti `verify-ca`), dan driver ini tidak bisa memeriksanya
tanpa nama host. Pakai `verify-full` untuk memeriksa sertifikat, atau hapus
`DB_SSLROOTCERT` untuk mengenkripsi tanpa pemeriksaan.

MySQL dan MariaDB mengambil CA yang menandatangani sertifikat server dari
`DB_SSLROOTCERT`, atau dari `MYSQL_ATTR_SSL_CA`, nama di
`config/database.php` Laravel, sehingga `.env` bersama bekerja untuk
keduanya. Seperti PDO MySQL, CA tanpa `DB_SSLMODE` berarti server
diverifikasi. `verify-ca` diperiksa seketat `verify-full`: lapisan TLS Dart
melaporkan rantai yang salah dan nama host yang salah dengan cara yang
sama, sehingga pemeriksaan host tidak bisa dilewati.

```dotenv
DB_CONNECTION=mysql
DB_HOST=db.internal
DB_SSLMODE=verify-full
DB_SSLROOTCERT=/etc/ssl/db-ca.pem
```

Server di Docker atau di host yang sama sering memakai sertifikat yang
dibangkitkan MySQL atau MariaDB saat pertama kali jalan, yang tidak
ditandatangani CA mana pun: `require` tersambung ke server itu,
`verify-full` menolaknya sebelum password dikirim.

#### MySQL tanpa TLS: public key server
<!-- sha256:49d012a49902 -->

Tanpa TLS, `caching_sha2_password` (bawaan MySQL 8) mengirim password yang
dienkripsi dengan RSA public key server setiap kali password akun belum
ada di cache server: login pertama setelah restart, setelah
`FLUSH PRIVILEGES`, atau setelah password diganti. Secara bawaan driver
meminta key itu dari server, seperti `--get-server-public-key` pada client
`mysql`. Penyerang aktif di jaringan bisa menyerahkan key miliknya sendiri
dan membaca password. Di jaringan yang tidak Anda percayai, pakai TLS,
atau pin key-nya:

```dotenv
DB_CONNECTION=mysql
DB_SSLMODE=disable
# public_key.pem milik server (di data directory-nya, atau
# SHOW STATUS LIKE 'Caching_sha2_password_rsa_public_key').
DB_MYSQL_SERVER_PUBLIC_KEY=/etc/mysql/server-public-key.pem
```

| Setelan | `DB_URL` | Arti |
| :-- | :-- | :-- |
| `DB_MYSQL_SERVER_PUBLIC_KEY` | `?server_public_key=` | file PEM berisi RSA public key server (`BEGIN PUBLIC KEY` atau `BEGIN RSA PUBLIC KEY`), seperti `MYSQL_ATTR_SERVER_PUBLIC_KEY` di PDO dan `--server-public-key-path` di client `mysql`. Key tidak pernah lagi diminta dari server |
| `DB_MYSQL_PUBLIC_KEY_RETRIEVAL` | `?public_key_retrieval=` | `false` tidak pernah meminta key dari server; `true` mengizinkannya. Tidak diisi: diizinkan kecuali ada key yang di-pin, seperti sebelumnya |

Hanya blok key pertama di file yang dipakai, tanpa teks di sekitarnya.
File yang tidak bisa dibaca atau tidak berisi RSA public key yang bisa
dipakai client untuk mengenkripsi (modulus ganjil 1024 sampai 16384 bit,
exponent ganjil mulai 3, DER yang ketat), dan nilai retrieval yang bukan
boolean, dilaporkan saat boot untuk koneksi default (juga oleh `dartisan
doctor`), dan saat koneksi lain pertama kali dipakai. Key ini hanya
berlaku untuk `caching_sha2_password`: driver tidak mengimplementasikan
`sha256_password`, dan menolak peralihan ke plugin itu atau ke
`mysql_clear_password`. Key yang dipin tidak mencegah server, atau pihak
yang menyamar sebagai server, mengalihkan login ke
`mysql_native_password`, yang mengirim hash password yang bisa diserang
secara offline: TLS dengan `verify-full` adalah perlindungan penuh. Lewat TLS, password dikirim lewat
TLS dan key tidak dipakai. Dengan retrieval dimatikan dan tanpa key, login
yang memerlukan password lengkap gagal dengan `Auth plugin
caching_sha2_password requires TLS, a pinned serverPublicKey, or
allowPublicKeyRetrieval: true`. MariaDB tidak memakai
`caching_sha2_password`, jadi kedua setelan itu tidak mengubah apa pun di
sana.

`DB_URL` yang menyebut MySQL menjadikan setiap koneksi `DB_*` koneksi
MySQL, termasuk `sqlite` default bila `DB_CONNECTION` tidak diisi: masing-
masing lalu berangkat dari setelan koneksi MySQL, termasuk key, retrieval,
dan `MYSQL_ATTR_SSL_CA` (dan URL PostgreSQL dari setelan PostgreSQL, yang
CA-nya hanya `DB_SSLROOTCERT`). Di `DB_URL`, `sslmode`, `sslrootcert`,
`sslcert`, `sslkey`, `server_public_key`, dan `public_key_retrieval`
diambil apa adanya (`00123` dan `null` adalah nama file atau nilai, bukan
angka atau kosong), dan yang kosong ditolak alih-alih dibaca sebagai
tidak diisi; `sslmode` harus berupa mode (`disable`, `allow`, `prefer`,
`require`, `verify-ca`, `verify-full`, `verifyfull`, atau `disabled`,
`preferred`, `required`, `verify-identity` milik MySQL), sehingga
`?sslmode=null` atau salah ketik ditolak alih-alih melemahkan
`DB_SSLMODE=verify-full`, padahal nilai env hanya memberi peringatan;
`sslcert` dan `sslkey`, sertifikat klien, milik PostgreSQL: MySQL dan
MariaDB tidak membacanya, jadi di sana keduanya diabaikan;
`public_key_retrieval` dibaca seperti `DB_MYSQL_PUBLIC_KEY_RETRIEVAL`
(`null` atau `0x1` ditolak). `ConnectionConfig.withUrl` yang dipanggil
langsung menolak URL yang mengubah koneksi PostgreSQL menjadi MySQL atau
sebaliknya, karena setelan TLS dan key-nya milik driver-nya sendiri:
terapkan URL ke koneksi driver yang disebutnya, seperti `DB_URL`. Key yang
diberikan langsung ke `MySqlDriver(serverPublicKey: ...)` mengikuti aturan
yang sama, hanya blok key-nya yang disimpan, dan client sendiri menolak
modulus di bawah 1024 bit.

### Beberapa database sekaligus
<!-- sha256:0903cf41b099 -->

Key `DB_*` mengonfigurasi satu database. Tambahkan yang lain dengan
pengaturannya sendiri di `bootstrap/app.dart`, misalnya dari URL dalam
bentuk `DB_URL` dari Laravel:

```dart
Application.configure(basePath: basePath ?? Directory.current.path)
    .withDatabaseConnection(
      'legacy',
      (env) => ConnectionConfig.fromUrl(env.string('LEGACY_DB_URL')),
    )
```

```dotenv
LEGACY_DB_URL=mysql://shop:secret@10.0.0.5:3306/shop
```

`ConnectionConfig.fromUrl` membaca URL `pgsql://`, `mysql://`, `mariadb://`,
dan `sqlite:`, dan query string-nya menetapkan `sslmode`, `pool`, `charset`,
dan `timezone`. URL `sqlite:` tidak punya query string: `?` di dalamnya
adalah bagian dari nama file. Koneksi yang driver-nya MySQL atau MariaDB
tetap perlu driver itu didaftarkan (`db:install mysql`).

Query dan model memilih koneksi berdasarkan nama:

```dart
final orders = await DB.table('orders', connection: 'legacy').get();

final class LegacyOrder extends Model {
  static final ModelDefinition<LegacyOrder> definition =
      ModelDefinition<LegacyOrder>(
        table: 'orders',
        connection: 'legacy',
        factory: LegacyOrder.new,
      );
  @override
  ModelDefinition<LegacyOrder> get modelDefinition => LegacyOrder.definition;
}
```

Transaksi berlaku per koneksi, seperti di Laravel. Query di koneksi lain di
dalam `DB.transaction(...)` tidak ikut bergabung, jadi tetap ter-commit
meskipun transaksinya di-rollback. `DB.transaction(..., connection:
'legacy')` memulai transaksinya sendiri di koneksi itu. Di dalamnya, koneksi
default tetap mengenal transaksinya sendiri: query di koneksi itu menjadi
bagian dari transaksi luar, `DB.transaction` di koneksi itu menjadi savepoint
di sana, dan `DB.inTransaction` bernilai true.

```dart
await DB.transaction(() async {
  final order = await Order.create({'total': 100});
  await DB.transaction(() async {
    await DB.table('orders', connection: 'legacy').insert({'id': order.id});
    // Part of the outer transaction, as a query on the default connection.
    await order.update({'exported': true});
  }, connection: 'legacy');
});
```

Dua database tidak di-commit bersamaan, jadi perhatikan urutannya:

- Transaksi dalam di-commit saat body-nya selesai. Sesudah itu transaksi luar
  masih bisa di-rollback, bersama semua yang dilakukan di koneksinya.
- `attempts:` mengulang transaksi, bukan savepoint. Saat transaksi dalam
  diulang, body-nya berjalan lagi, dan apa yang ditulis percobaan yang gagal di
  koneksi luar tetap ada. Tulislah di sana setelah transaksi dalam selesai.
  Transaksi hanya diulang untuk error di koneksinya sendiri: deadlock di
  koneksi luar diteruskan ke transaksi luar, sedangkan untuk deadlock di
  koneksi dalam, transaksi dalam itulah yang memerlukan `attempts:`.
- Savepoint di koneksi luar berakhir bersama body transaksi dalam yang
  membukanya. Jika body itu dihentikan (`timeout:`-nya terlampaui, atau
  dibatalkan), gagal, atau selesai tanpa meng-`await` savepoint tersebut,
  savepoint itu di-rollback dan transaksi luar berjalan terus tanpanya. Apa pun
  yang masih diminta body itu dari koneksi luar akan melempar
  `TransactionTimeoutException`, `OperationCancelledException`, atau
  `StateError`. Body yang dihentikan mendapat error itu dari semua koneksi,
  kecuali di dalam `CancellationToken.uncancellable`: yang berjalan di sana
  tetap bisa memakai koneksi tanpa transaksi, sehingga lock yang diambil di
  situ tetap dilepas.
- Jika transaksi luar berakhir lebih dulu (`timeout:`-nya terlampaui, atau
  body-nya tidak meng-`await` transaksi dalam), transaksi dalam tetap berjalan
  dan di-commit atau di-rollback sendiri. Apa pun di sana yang menyebut koneksi
  luar akan melempar error yang sama, termasuk savepoint di koneksi itu yang
  sedang ditunggu body transaksi dalam.
- Query di koneksi luar yang sudah dipanggil body transaksi dalam tanpa
  `await` tetap diselesaikan, dan transaksi luar menunggunya. Jika query itu
  gagal, transaksi luar di-rollback, sedangkan transaksi dalam mungkin sudah
  di-commit.
- Pakai urutan koneksi yang sama di cabang-cabang yang berjalan bersamaan
  (`Future.wait`). Dengan SQLite atau pool berisi satu koneksi, dua cabang yang
  mulai dengan urutan terbalik saling menunggu koneksi yang dipegang yang lain.

### Membandingkan migrasi dengan database
<!-- sha256:95df8d2db86d -->

`dartisan schema:diff` menjalankan migrasi aplikasi di database scratch
yang kosong, lalu membandingkan hasilnya dengan database yang sedang
dipakai, tabel demi tabel dan kolom demi kolom. Yang dilaporkan:

- tabel dan kolom yang dibuat migrasi tetapi tidak ada di database, atau
  sebaliknya;
- per kolom, perbedaan type, nullability, default (termasuk ekspresi
  lawan literal), generation, auto increment, dan, di MySQL dan MariaDB,
  `ON UPDATE CURRENT_TIMESTAMP` (`useCurrentOnUpdate()` di Laravel).
  Keyword SQL di sebuah
  default (`CURRENT_TIMESTAMP`, `NULL`) cocok dalam huruf apa pun; string
  literal dibandingkan seperti yang disimpan database, sehingga `'true'`
  dan `'TRUE'` berbeda. Migrasi memberi kolom `ON UPDATE` dengan
  [`useCurrentOnUpdate()`](#modifier-kolom-yang-bergantung-pada-database);
- per tabel, sejak 1.37.0, primary key, unique key, index, foreign key, dan
  check yang hanya ada di satu sisi, menurut isinya dan bukan namanya:
  `UNIQUE (email)`, `FOREIGN KEY (user_id) REFERENCES users (id) ON DELETE
  CASCADE`. Yang berbeda di kedua sisi muncul di dua baris. Kondisi partial
  index dan ekspresi functional index ikut dihitung, begitu juga panjang
  prefix di MySQL dan MariaDB. SQLite menyimpan index seperti itu persis
  seperti ditulis, dan begitu pula ia dibandingkan: `WHERE` dan `where`, atau
  `sku` dan `"sku"`, adalah perbedaan di sana. `enum` di PostgreSQL adalah
  sebuah check, seperti di Laravel.

Yang tidak dibandingkan, dan disebut di output serta help-nya: nama key dan
index, apakah unique key di PostgreSQL berupa constraint atau index saja (`ON
CONFLICT ON CONSTRAINT` butuh constraint-nya), character set dan collation,
comment, view, trigger, function, type dan domain yang dibuat dengan `CREATE`,
sequence ([di bawah](#sequence-postgresql-saat-cutover)), hak akses, dan
penyimpanan tabel (engine, partisi); di SQLite, check, apakah sebuah foreign
key ditunda (`DEFERRABLE INITIALLY DEFERRED`), dan apa yang dilakukan sebuah
key saat konflik (`UNIQUE ON CONFLICT IGNORE`). Periksa sendiri (`SHOW CREATE
TABLE` di MySQL dan MariaDB, `pg_dump --schema-only` di PostgreSQL). Terutama
trigger: database yang dipakai bersama Laravel dan Daravel tetap memilikinya,
sedangkan yang dibangun migrasi tidak punya.

Beberapa perbedaan memang wajar pada database buatan Laravel 12: `json()`-nya
adalah `json` di PostgreSQL, sedangkan migrasi di sini membuat `jsonb`; tabel
`cache` yang dibuatnya sebelum 12.55 memakai `integer` untuk `expiration`, begitu
juga yang dibuat Daravel sebelum 1.37, sedangkan migrasi framework kini membuat
`bigint`; dan kolom generated dibiarkan nullable di SQLite, MySQL, dan MariaDB.

Command ini keluar dengan kode 0 bila database cocok, 1 bila ada
perbedaan, dan 2 bila tidak bisa berjalan (koneksi yang gagal, migrasi
yang melempar error, database scratch yang ditolak, aplikasi yang gagal
boot, database sementara yang tidak bisa di-drop, role PostgreSQL yang
hanya melihat sebagian kolom tabel yang dibandingkan, karena
`information_schema` hanya mencantumkan kolom yang diberi hak akses:
berikan `SELECT` atas seluruh tabel kepadanya), sehingga langkah CI bisa
menjadi gerbang cutover ke database yang dibangun Laravel:

```bash
dart run bin/dartisan.dart schema:diff --connection=mysql://app:secret@db.internal:3306/laravel
dart run bin/dartisan.dart schema:diff --tables=users --tables=orders
```

```
+-------+---------------+--------------------------+------------+-------------------------------+
| Table | Column        | Difference               | Migrations | Database                      |
+-------+---------------+--------------------------+------------+-------------------------------+
| users | ts_created_at | default                  | NULL       | unix_timestamp() (expression) |
| users | legacy_flag   | column not in migrations |            | tinyint(1)                    |
+-------+---------------+--------------------------+------------+-------------------------------+
2 difference(s).
```

- **`--connection`** adalah database yang dibandingkan, berupa nama
  koneksi atau URL. Default-nya koneksi default. Command hanya
  membacanya. File SQLite dibuka read-only, sehingga SQLite tidak pernah
  menulis ke file database itu (koneksi read-only tidak me-rollback
  journal dan tidak melakukan checkpoint write-ahead log; pada database
  dalam mode WAL ia bisa membuat atau memperbarui file `-wal` dan `-shm`
  yang dipakai para pembacanya untuk berkoordinasi). Online backup SQLite
  menyalin halaman-halamannya dalam satu transaksi baca, sebuah snapshot
  yang konsisten di bawah lock milik SQLite sendiri, termasuk write-ahead
  log dan file yang di-link, ke direktori sementara yang hanya bisa
  dibaca pemiliknya. Salinan per halaman tidak membutuhkan collation atau
  function aplikasi. Command membaca snapshot itu dan menghapusnya di
  akhir, juga saat Ctrl-C atau `SIGTERM`; bila tidak bisa dihapus, command
  keluar dengan kode 2 dan menyebut direktorinya. Database yang dikunci
  penulis lebih dari 5 detik, atau yang tidak bisa dibaca koneksi
  read-only (journal yang ditinggalkan proses yang crash), keluar dengan
  kode 2, begitu juga snapshot yang gagal (disk penuh). Salinan dibuat
  25.600 page sekaligus (100 MB untuk ukuran page SQLite yang biasa):
  Ctrl-C menghentikannya di antara dua langkah, begitu juga lock yang
  membuat tidak ada yang tersalin selama 5 detik (sejak 1.37.0). Selama
  masih berjalan, salinan boleh memakan waktu seperlunya, dan penulis
  database menunggunya kecuali database dalam mode WAL. File yang tidak
  ada ditolak (kode 2), bukan dibuat. Aplikasi di-boot
  lebih dulu, seperti pada setiap command `dartisan`, jadi apa yang
  dilakukan provider-nya saat boot (query di koneksi default) sudah
  terjadi sebelum command mulai; janjinya mencakup apa yang dilakukan
  `schema:diff`.
- **`--scratch`** adalah tempat migrasi dijalankan, berupa nama koneksi
  atau URL. Database itu harus tidak punya tabel: command menolak yang
  punya tabel, yang sama dengan database yang dibandingkan (menurut host
  dan nama, lalu menurut apa kata server-nya, sehingga dua nama host dari
  satu server tidak lolos), atau SQLite di memori (`:memory:`, setiap koneksinya punya database sendiri).
  Database scratch SQLite adalah file baru yang dibuat command dan
  dihapusnya di akhir: path yang sudah berisi sesuatu (file, link, file
  `-wal`, `-journal`, atau `-shm`) ditolak, dan file itu hanya dibuat di
  tempat yang masih kosong, sehingga ia tidak bisa menjadi database yang
  dibandingkan dengan nama lain. Direktorinya di-resolve sebelum file itu
  dibuat, dan command memakai serta menghapus file itu menurut path hasil
  resolve tersebut, juga bila sebuah link di jalan menuju ke sana berubah
  selama command berjalan; file yang tidak bisa dihapusnya
  disebutkan, dan command keluar dengan kode 2. Di MySQL dan MariaDB, database tempat
  koneksi berada dibandingkan dengan namanya seperti server membandingkan
  nama (`lower_case_table_names`). Migrasi dijalankan di sana, lalu semua tabel di-drop lagi
  sesudahnya, juga bila sebuah migrasi melempar error. Di PostgreSQL,
  MySQL, dan MariaDB, koneksinya diperiksa berada di database-nya sendiri
  (`current_database()`, `DATABASE()`) sebelum pemeriksaan kosong,
  sebelum migrasi, dan sebelum dikosongkan; koneksi yang berada di
  database lain (`USE` di `init_commands`) ditolak. Apa kata server
  tentang dirinya dibaca di kedua sisi, tingkat demi tingkat, masing-masing
  beserta nama database-nya: di PostgreSQL `system_identifier` (dari
  `pg_control_system()`) dan waktu mulai server; di MySQL `@@server_uuid`
  serta `@@hostname` dengan `@@port` (port server, bukan port koneksi;
  MariaDB tidak punya `@@server_uuid`). Sama di tingkat mana pun yang
  terbaca di kedua sisi berarti database yang sama. Tingkat yang ditolak
  server karena tidak ada hak atau nama dilewati; bila kedua sisi tidak
  punya tingkat yang sama, command juga menolak (kode 2) dan menyebut apa
  yang tidak bisa dibacanya.
- **Migrasi dijalankan dalam aplikasinya sendiri**, yang di-boot dengan
  database scratch sebagai satu-satunya koneksi. Migrasi yang menulis
  lewat `DB`, mendorong job ke queue `database`, atau memicu event yang
  listener-nya menulis, menulis ke database scratch, tidak pernah ke
  database yang dibandingkan. Migrasi yang menyebut koneksi lain
  (`DB.connection('mysql')`) gagal, dan command keluar dengan kode 2. Tabel
  Horizon, activity log, session, broadcasting, dan Pulse, yang dibuat di koneksi
  dari pengaturannya (`HORIZON_STORE_CONNECTION`), juga dibuat di database
  scratch. Bila yang dibandingkan adalah koneksi default dan pengaturannya
  menyebut koneksi lain, tabel yang tidak ada di sana bukan perbedaan: satu
  baris menyebut tabel itu, koneksinya, dan apa yang harus dijalankan untuk
  membandingkannya di sana (`--connection=<koneksi itu> --tables=<tabel>`).
  Dengan `--connection` lain, terutama sebuah URL, tabel yang tidak ada selalu
  menjadi perbedaan, juga bila pengaturannya menempatkan tabel itu di koneksi
  lain: command tidak bisa tahu untuk apa database itu. Barisnya lalu menyebut
  di mana pengaturan itu menempatkannya. Pengaturan yang menyebut koneksi
  default sama dengan tidak diisi.
- **Tanpa `--scratch`**, migrasi dijalankan di database sementara pada
  server database yang dibandingkan: `<database>_schema_diff_<suffix>`,
  yang di-drop di akhir, juga saat Ctrl-C atau `SIGTERM` (command lalu
  keluar dengan kode 130 atau 143). Untuk SQLite, itu berupa file
  sementara. Koneksinya memakai options koneksi database yang
  dibandingkan, kecuali `init_commands`, yang `USE`-nya akan membawanya
  kembali ke sana, dan di PostgreSQL `search_path` berisi `public`,
  tempat tabelnya berada. Cara ini butuh hak untuk membuat database. Tanpa hak itu,
  berikan database kosong lewat `--scratch`. Di PostgreSQL, sesi yang
  masih terbuka padanya diakhiri dulu, sehingga drop tidak menunggunya.
  Database sementara yang tidak bisa di-drop (user yang boleh membuat
  tetapi tidak boleh men-drop) disebut namanya, dan command keluar dengan
  kode 2, apa pun hasil perbandingannya.
- **Database scratch harus sejenis dengan yang dibandingkan.** Keduanya
  PostgreSQL, keduanya MySQL, atau keduanya MariaDB: type kolom di antara
  mereka berbeda dengan sendirinya. Database scratch dengan driver lain
  ditolak sebelum koneksi apa pun. MySQL dan MariaDB dibedakan dari yang
  dilaporkan server (`VERSION()`), bukan dari URL: URL `mysql://` dan
  `mariadb://` ke satu MariaDB dianggap sejenis.
- **`APP_ENV=production` butuh `--force`**, seperti `migrate:fresh` dan
  `db:transfer`, karena command ini membuat dan men-drop database. Berikan
  flag itu untuk pemeriksaan CI terhadap server yang mirip production.
- **`--tables`** membatasi perbandingan, diulang untuk setiap tabel. Ledger
  `migrations` tidak pernah dibandingkan.
- **Di SQLite, type dibandingkan tanpa membedakan huruf besar-kecil dan
  panjang**: tabel yang dibangun Laravel menulis `varchar`, tabel yang sama
  dari Daravel `VARCHAR(255)`, dan SQLite tidak menghiraukan panjangnya
  (hanya `tinyint(1)`, sebuah boolean bagi `model:sync`, yang bukan
  `tinyint`). Primary key yang tampak seperti rowid tetapi bukan
  (`INTEGER(8) PRIMARY KEY`, `INTEGER PRIMARY KEY DESC`, tabel
  `WITHOUT ROWID`), sehingga SQLite tidak menomori sendiri baris-barisnya,
  disebut sebagai key tersendiri: `PRIMARY KEY (id) (not the rowid)`. Keyword
  sebuah default (`current_timestamp` dan
  `CURRENT_TIMESTAMP`) juga cocok dalam huruf apa pun; string berkutip tetap
  dengan huruf aslinya. Default dibandingkan sebagai nilainya dan apakah
  ia ekspresi, bukan sebagai teks yang ditampilkan. SQLite melaporkan
  default persis seperti di `CREATE TABLE`, jadi literal dibandingkan
  sebagai nilai yang diterima kolom darinya (sejak 1.37.0): `draft` dan
  `'draft'`, `0x10` dan `16`, serta tanpa default dan `NULL` adalah sama,
  begitu juga `'0'` dari Laravel dan `0` dari migrasi di kolom integer.
- **String ditampilkan dalam tanda kutip** bila database melaporkannya
  tanpa kutip (MySQL), sehingga `none` berarti tanpa default dan `'none'`
  adalah string itu.

Type dibandingkan seperti yang dilaporkan `Schema.getColumns`, tetapi di
PostgreSQL (sejak 1.37.0) seperti yang ditulis `format_type`, dengan
panjangnya: `character varying(100)` bukan `character varying(255)`, dan
`text[]` bukan `integer[]`. Dengan `APP_ENV=production`, `mcp:serve` tidak
membuka command ini (command ini membuat database); jalankan di terminal.

### Menyalin data antar-database
<!-- sha256:9e0d363648ae -->

`dartisan db:transfer` menyalin data aplikasi ke database lain, misalnya
dari file SQLite yang dipakai saat development ke PostgreSQL:

```bash
dart run bin/dartisan.dart db:transfer --from=sqlite --to=pgsql://app:secret@db.internal:5432/app
dart run bin/dartisan.dart db:transfer --from=sqlite --to=pgsql --dry-run   # menghitung, tidak mengubah apa pun
```

`--from` dan `--to` menerima nama koneksi (`sqlite`, `pgsql`, nama dari
`withDatabaseConnection`) atau URL. Key `DB_*` mengonfigurasi semua koneksi
bawaan sekaligus, jadi URL adalah cara agar satu `.env` menjangkau dua
database.

- **Skema.** Target lebih dulu dimigrasi dengan migrasi dari aplikasi
  (`--no-migrate` bila sudah). Setiap database mendapat tipe kolomnya
  sendiri, bukan terjemahan DDL dari sumber. Tabel yang oleh sebuah
  pengaturan ditempatkan di koneksi lain (`ACTIVITY_LOGGER_DB_CONNECTION`)
  juga dibuat di target, dan tidak ada yang dibuat di koneksi itu. Tabel
  yang tidak dibuat oleh migrasi mana pun dicantumkan lalu dilewati, dan
  catatan `migrations` tidak pernah disalin.
- **Urutan dan atomisitas.** Tabel disalin mulai dari induknya, mengikuti
  foreign key di target, dalam satu transaksi di target. Kegagalan
  membiarkan target seperti semula. Di PostgreSQL, foreign key ditunda
  selama penyalinan dan dicek sekali di akhir, sehingga baris yang merujuk
  baris setelahnya (kategori yang induknya datang belakangan) atau tabel
  yang saling merujuk tetap tersalin. Definisinya dipulihkan sebelum commit.
- **Nilai.** `0`/`1` menjadi boolean di PostgreSQL, begitu juga teks yang
  diterimanya sebagai boolean (`on`, `no`); teks lain ditolak. Dokumen JSON, jam,
  interval, atau range dari PostgreSQL tiba sebagai teks yang ditampilkan
  PostgreSQL, dengan semua digitnya. Tanggal menjadi `Y-m-d H:i:s` dari
  Laravel di SQLite dan MySQL, dengan pecahan detik sebanyak yang disimpan
  kolomnya (sejak 1.35.0): enam digit di `DATETIME(6)`, tanpa pecahan di
  `DATETIME` biasa. Digit selebihnya dipotong, tidak dibulatkan, juga di
  PostgreSQL (sejak 1.38.0).
- **Yang tidak dapat disimpan target.** Nilai yang ditolak target menghentikan
  penyalinan, dan target tetap seperti semula. Bila sebuah database akan
  mengubah nilai tanpa berkata apa pun, perintah ini yang mengatakannya (sejak
  1.38.0):

  | Target | Nilai | Yang terjadi |
  | :-- | :-- | :-- |
  | SQLite | angka lebih dari sekitar 15 digit di kolom `decimal()` | angka terdekat ditulis, dan sebuah catatan menghitungnya |
  | SQLite | `NaN` dari PostgreSQL | `NULL`, dan sebuah catatan menghitungnya |
  | semua | tanggal MySQL tanpa bulan atau hari (`0000-00-00`) | `NULL`, seperti dibaca Daravel, dan sebuah catatan menghitungnya |
  | MySQL | `1.5` untuk bilangan bulat, nilai tak hingga | ditolak |
  | PostgreSQL | teks dengan U+0000 | ditolak |

  Yang tidak disebutkan: digit di belakang koma yang tidak dimiliki
  `decimal(8, 2)` dibulatkan oleh PostgreSQL dan MySQL, dan kolom presisi
  tunggal menyimpan sekitar 7 digit; kolom `date` hanya mengambil harinya;
  `-0.0` menjadi `0.0` di SQLite; `jsonb()` dan JSON milik MySQL mengubah urutan
  key dan menyimpan yang terakhir dari dua key bernama sama, dan MySQL menyimpan
  angka di dalam JSON sebagai double.
- **Kolom generated.** Target menghitung kolom generated-nya sendiri, dan
  penyalinan tidak menulis apa pun ke kolom itu; bila kolom bernama sama
  di sumber adalah kolom biasa, sebuah catatan menyebut kolom itu tidak
  disalin. Kolom generated di sumber dibaca seperti kolom lain, sehingga
  nilainya sampai ke kolom biasa di target.
- **Id.** Baris mempertahankan primary key-nya, dan baris berikutnya mendapat id
  yang akan didapatnya di source: id yang pernah diberikan kepada baris yang
  kini sudah tidak ada tidak diberikan lagi (sejak 1.38.0), sejauh source
  mengingatnya, seperti SQLite untuk `AUTOINCREMENT` (`id()`) dan PostgreSQL
  untuk role yang boleh membaca sequence-nya. Di MySQL itu memerlukan
  `ALTER TABLE ... AUTO_INCREMENT`, yang tidak dikembalikan oleh transaksi mana
  pun: bila baris-baris terakhir di source sudah dihapus, ia dijalankan sebelum
  baris pertama, jadi penyalinan yang gagal setelahnya meninggalkan tabel kosong
  dengan angka yang lebih tinggi; bila angkanya harus turun, ia dijalankan setelah
  penyalinan. Ia menunggu sampai tidak ada yang membaca tabel itu dalam sebuah
  transaksi. Sebuah catatan memberi tahu bila ia tidak dapat dijalankan.
  Sequence PostgreSQL (dari
  kolom `serial` dan identity) dilanjutkan setelah id tertinggi yang
  disalin, sehingga insert berikutnya tidak bertabrakan; pada tabel kosong
  mulai dari start sequence itu sendiri (`START WITH 1000`), dan sequence
  menurun dilanjutkan di bawah id terendah. Id yang berada sebelum rentang
  sequence (id eksplisit di bawah `MINVALUE`-nya) juga membuatnya tetap di
  start-nya. Sequence dipindahkan dengan `ALTER SEQUENCE ... RESTART`,
  yang ikut di-rollback bersama baris-barisnya bila transfer gagal; role di
  `--to` harus memilikinya ([di bawah](#sequence-postgresql-saat-cutover)). Id
  yang sampai ke ujung sebuah sequence (`MAXVALUE`-nya), juga bila barisnya sudah
  tidak ada, tidak menyisakan id berikutnya: transfer berhenti dan tidak mengubah
  apa pun. Satu
  hal tidak dikembalikan oleh transfer yang gagal: nomor yang diambil kolom
  `serial` atau identity untuk baris salinan karena source tidak punya kolom
  itu. PostgreSQL tidak pernah menarik kembali sebuah nomor, jadi baris
  berikutnya mendapat nomor yang lebih tinggi.
- **Keamanan.** Tabel target yang sudah berisi baris menghentikan transfer
  kecuali `--truncate` menggantikannya. Dengan `APP_ENV=production`, perlu
  `--force`. Baris dibaca dalam potongan sebesar `--chunk` (500), masing-masing
  mulai setelah primary key terakhir dari potongan sebelumnya, juga bila key-nya
  terdiri dari beberapa kolom (sejak 1.35.0). Tabel tanpa primary key dibaca
  dengan offset, dan setiap potongan lebih lama daripada yang sebelumnya; begitu
  juga tabel yang key-nya punya kolom yang boleh `NULL` di SQLite, atau yang bukan
  bilangan bulat, teks, atau UUID di database lain. `--tables=users,posts`
  membatasi penyalinan. `--truncate` berhenti bila ia akan menghapus atau
  mengubah baris tabel yang tidak ikut disalin, lewat foreign key dengan
  `ON DELETE CASCADE`, `SET NULL`, atau `SET DEFAULT` (sejak 1.37.0): salin
  tabel itu juga, atau kosongkan sendiri. Pihak lain baru bisa menulis
  ke tabel-tabel target setelah penyalinan selesai; di MySQL dan MariaDB, yang
  tidak punya lock seperti itu, baris yang masuk sementara itu menghentikan
  penyalinan dengan error (sejak 1.38.0), dan tidak ada yang disalin. Sumber dan target yang merupakan satu
  database ditolak, juga lewat path lain ke file SQLite yang sama atau sebagai
  `localhost` dan `127.0.0.1`; dua nama host milik satu server, atau socket dan
  port-nya, tidak dikenali sebagai satu.
- **Sumber yang sedang dipakai.** Semua tabel dibaca dalam satu transaksi, seperti
  keadaannya saat penyalinan mulai (sejak 1.38.0), sama dengan `pg_dump` dan
  `mysqldump --single-transaction`: tidak ada baris yang tiba tanpa baris yang
  dirujuknya, dan aplikasi tetap bisa menulis. Yang ditulis setelah penyalinan
  mulai tidak ada di target. Untuk cutover, hentikan dulu aplikasinya:
  `dartisan down` menghentikan request, worker queue, dan task terjadwal, tetapi
  bukan yang sudah sedang berjalan. Di MySQL dan MariaDB ini berlaku untuk tabel
  InnoDB; tabel MyISAM dibaca seperti keadaannya saat itu.

  Penyalinan yang lama membebani sumber sampai selesai. PostgreSQL tidak bisa
  membersihkan baris yang diubah atau dihapus sejak itu, sehingga tabel yang
  sibuk membesar; MySQL menyimpan versi lama baris-barisnya, dan SQLite berkas
  `-wal`-nya, yang membesar sebanyak yang ditulis. (Berkas SQLite memakai mode
  WAL sejak pertama kali dibuka Daravel. Bila tidak bisa, seperti di beberapa
  network drive, siapa pun yang menulis ke sana menunggu sampai penyalinan
  selesai, atau gagal dengan `database is locked`; perintahnya mengatakannya.)
  Di PostgreSQL, migrasi atau `TRUNCATE` pada tabel yang disalin menunggu
  sampai penyalinan selesai, dan semua query ke tabel itu ikut menunggu di
  belakangnya. Di MySQL begitu juga setelah tabelnya dibaca; sebelum itu ia
  langsung berjalan dan penyalinan berhenti dengan error. Jangan memigrasi
  sumber selama itu. Koneksi sumber yang putus mengakhiri penyalinan, dan
  baris target tetap seperti semula; `idle_in_transaction_session_timeout` di
  PostgreSQL harus lebih lama daripada waktu menulis satu potongan.

### Sequence PostgreSQL saat cutover
<!-- sha256:21ade82b9b4d -->

Kolom `serial` atau identity mengambil nomornya dari sebuah sequence, objek
tersendiri di samping tabel, dengan posisi, pemilik, dan hak akses. Apa yang
harus dilakukan saat cutover bergantung pada tempat baris-barisnya:

- **Database yang sama**, Laravel dan Daravel berdampingan atau bergantian:
  tidak ada yang perlu dipindahkan. Keduanya mengambil nomor berikutnya dari
  sequence yang sama. Bila Daravel terhubung dengan role yang berbeda dari
  Laravel, role itu butuh hak selain hak atas tabel: `USAGE` pada sequence
  kolom `serial`, yang dibuat `id()` di Laravel (tanpa itu insert gagal dengan
  "permission denied for sequence"); kolom identity tidak membutuhkannya.

  ```sql
  GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO app;
  -- dan untuk tabel yang nanti dibuat role laravel:
  ALTER DEFAULT PRIVILEGES FOR ROLE laravel IN SCHEMA public
    GRANT USAGE, SELECT ON SEQUENCES TO app;
  ```

- **Disalin dengan `db:transfer`**: setiap sequence dipindahkan ke belakang id
  tertinggi yang disalin atau pernah diberikan di source. Itu adalah `ALTER SEQUENCE ... RESTART`, yang oleh
  PostgreSQL hanya diizinkan bagi pemilik sequence; `UPDATE` padanya, yang
  cukup untuk `setval`, tidak cukup di sini ("must be owner of sequence", dan
  tidak ada yang disalin). Jalankan transfer sebagai role pemilik tabel, atau
  sebagai anggotanya (`GRANT laravel TO app`). Sequence milik kolom `serial`
  atau identity selalu berpemilik sama dengan tabelnya:
  `ALTER TABLE users OWNER TO app` ikut memindahkannya, dan `ALTER SEQUENCE`
  sendiri tidak bisa mengubahnya.
- **Disalin dengan cara lain** (`COPY`, `INSERT ... SELECT`, logical
  replication): baris datang dengan id-nya dan sequence tetap di tempatnya,
  sehingga insert pertama bertabrakan dengannya. Pindahkan setiap sequence
  setelah baris terakhir datang dan sebelum insert pertama; ini butuh `UPDATE`
  pada sequence:

  ```sql
  SELECT setval(pg_get_serial_sequence('users', 'id'), max(id)) FROM users;
  ```

  Pada tabel kosong, perintah itu tidak mengubah apa pun. Untuk sequence yang
  menghitung mundur (`INCREMENT BY -1`), pakai `min(id)`. Bila semua id yang
  disalin di bawah minimum sequence itu (biasanya 0 ke bawah), `setval`
  menolaknya ("value 0 is out of bounds"): biarkan sequence di tempatnya,
  nomor-nomornya masih bebas.
- **Sequence yang tidak dimiliki kolom mana pun** (`DEFAULT
  nextval('users_seq')` yang ditulis tangan, di skema lama) tidak ditemukan
  `pg_get_serial_sequence`, dan `db:transfer` membiarkannya di tempatnya.
  Berikan dulu ke kolomnya: `ALTER SEQUENCE users_seq OWNED BY users.id`.

`schema:diff` menunjukkan apakah sebuah kolom menghitung, dan menampilkan nama
sequence-nya bila default-nya berbeda, tetapi bukan posisi sequence itu atau
siapa pemiliknya. Periksa itu sebelum cutover:

```sql
SELECT sequencename, sequenceowner, last_value FROM pg_sequences;
```

### Statement timeout di MySQL dan MariaDB
<!-- sha256:969d25cb1ca0 -->

`DB_QUERY_TIMEOUT` (30 detik) membatasi setiap statement, kecuali skrip yang
dijalankan dengan `DB.unprepared` di PostgreSQL: skrip itu hanya dihentikan
oleh timeout milik job atau request yang menjalankannya, atau oleh
`SET statement_timeout` di dalam skrip. Di MySQL dan
MariaDB, server yang menegakkannya: setiap koneksi pool mengaturnya sekali,
tanpa koneksi kedua ke server. Statement yang dihentikan timeout gagal
dengan `StatementTimeoutException` (sebagai `previous` dari
`QueryException`) dan tidak pernah diulang. Dalam mode `server` dengan
timeout 1,5 detik atau lebih, termasuk default-nya, penantian lock baris
berakhir lebih dulu, dengan error 1205, yang diulang (lihat di bawah).

| `statement_timeout_mode` | Cara | Catatan |
| :-- | :-- | :-- |
| `server` (default) | MySQL 5.7.8+ `max_execution_time`, MariaDB 10.1+ `max_statement_time` | MySQL hanya membatasi `SELECT`; backstop 5 detik kemudian menutup koneksi yang belum juga menjawab, lalu pool membuka koneksi baru |
| `client` | `KILL QUERY` lewat koneksi kedua, seperti sebelumnya | Untuk user database yang tidak boleh `SET SESSION` variabel ini; driver juga kembali ke mode ini, dengan satu peringatan, bila server menolak |

MariaDB (diukur pada 11.8) menghentikan sebagian statement tanpa error:
statement yang saat itu masih direncanakannya dijawab seolah-olah tidak ada yang
ditemukan, yaitu tanpa baris, dengan hitungan 0, atau `UPDATE` atas 0 baris.
`CALL` atas prosedur yang berisi statement seperti itu menjawab bahwa semuanya
beres. Itu terutama terjadi bila server sempat diam selama `DB_QUERY_TIMEOUT`:
mesin virtual yang dijeda, atau disk yang tidak menjawab. Karena itu, dalam mode
`server`, sesudah setiap statement yang selama itu atau hampir, Daravel bertanya
kepada MariaDB berapa statement yang sudah dihentikannya, lalu melempar
`StatementTimeoutException` yang tidak diberikan server. Pertanyaan itu juga
sebuah statement: `FOUND_ROWS()`, `ROW_COUNT()`, dan `SHOW WARNINGS` tepat
sesudah statement yang selambat itu menjawab untuk pertanyaan tersebut. `CALL`
yang gagal seperti ini mungkin sudah selesai bekerja, sama seperti bila error
itu datang dari server. Skrip yang dijalankan dengan `DB.unprepared` dipercaya.
Bila hal itu tidak bisa diketahui (proxy bisa menolak pertanyaan itu, atau
menanyakannya ke koneksi lain), pembacaan, `UPDATE`, atau `DELETE` yang selama
itu dan tidak menemukan apa pun dianggap habis waktu.

Dalam mode `client`, dan saat waktu job atau request sudah habis, `UPDATE` atau
`DELETE` di MariaDB yang sesudah waktunya mengatakan tidak mengubah apa pun juga
dianggap habis waktu, sedangkan `CALL` yang mengatakan selesai dipercaya. Tidak
ada yang menunjukkan bila sebuah statement berakhir seperti itu karena
`KILL QUERY` dari pihak lain, atau karena batas lebih pendek yang dipasang
aplikasi sendiri (`SET STATEMENT max_statement_time`).

Di dalam transaksi, backstop berlaku di tempat server menjawab, atau
menghentikan statement-nya, dalam waktu itu: pada `SELECT`, saat transaksi
bersarang memasang atau melepas savepoint-nya, dan di kedua mode pada awal
transaksi serta `COMMIT`-nya. Koneksi yang diam saja pada salah satunya sudah
hilang (host yang lenyap, firewall yang melupakannya), dan server me-rollback apa
yang masih terbuka. `COMMIT` tanpa jawaban adalah
[`UnknownCommitException`](#saat-tidak-ada-yang-tahu-apakah-sudah-di-commit).
Yang mungkin memang bekerja lebih lama tetap ditunggu: statement tulis (MariaDB
menghentikannya tepat waktu, tetapi baru menjawab setelah tulisannya dibatalkan),
`CALL`, `ALTER TABLE`, skrip `DB.unprepared`, dan di kedua mode rollback transaksi
bersarang, yang lamanya mengikuti apa yang dibatalkannya. Teks lain yang tidak
diawali `SELECT` juga ditunggu: `SHOW`, `WITH`, yang bisa berupa statement tulis,
dan `SELECT` di belakang komentar. Begitu juga `SELECT` dengan batas waktunya
sendiri, lewat `/*+ MAX_EXECUTION_TIME(600000) */` atau `SET SESSION` sebelumnya
dalam transaksi itu, dan setiap `SELECT` sesudah `CALL` atau skrip, yang mungkin
telah mengubah batas waktu itu. `SET SESSION` di luar transaksi, misalnya di
`onConnectionOpen`, tidak dihitung. Bila `COMMIT` bisa
lebih lama daripada `DB_QUERY_TIMEOUT` ditambah lima detik, misalnya karena
backup yang memegang `FLUSH TABLES WITH READ LOCK`, naikkan timeout itu.

Dalam transaksi, beri hint itu juga pada `SELECT` atas stored function yang
menulis, bila ia bisa lebih lama dari itu. MySQL tidak menghentikan `SELECT`
seperti itu, MariaDB baru menjawab setelah tulisannya dibatalkan, dan teksnya
tidak menunjukkannya: koneksinya akan ditutup di sana, dan transaksinya hilang.

Timeout milik job atau request yang menjalankan statement itu berlaku di kedua
mode, juga di dalam transaksi: `KILL QUERY` lewat koneksi kedua menghentikan
statement-nya
([Operasional](operations.md#request-yang-melewati-timeout)). Setiap koneksi
juga memasang `innodb_lock_wait_timeout` (default server 50 detik), jadi
statement yang menunggu lock baris, baik statement tulis maupun locking
read (`lockForUpdate`, `sharedLock`), gagal dengan error 1205, yang diulang
`transaction(attempts:)` sesudah seluruh percobaan di-rollback, seperti
Laravel mengulang "Lock wait timeout exceeded". Dalam mode `server` lock
wait-nya adalah `DB_QUERY_TIMEOUT` dikurangi setengah detik, dibulatkan ke
bawah (29 detik untuk 30 detik, 1 detik untuk 2 detik), jadi
berakhir sebelum statement timeout, yang di MariaDB membatasi setiap
statement dan di MySQL setiap `SELECT`, termasuk locking read.

Lock wait tidak bisa kurang dari 1 detik, jadi untuk `DB_QUERY_TIMEOUT` di
bawah 1,5 detik nilainya adalah timeout dibulatkan ke atas ditambah satu
detik (2 detik untuk 1 detik), dan statement timeout yang mengakhiri
penantian setiap statement yang dibatasinya, tanpa diulang: setiap
statement di MariaDB (error 1969), `SELECT` di MySQL (error 3024).
Statement tulis di MySQL, yang tidak dibatasi `max_execution_time`,
menunggu lock wait yang lebih lama itu dan gagal dengan 1205. Dalam mode
`client`, dan saat driver kembali ke mode itu, lock wait-nya adalah
`DB_QUERY_TIMEOUT` dibulatkan ke atas.

Di MySQL, statement tulis yang lama berjalan tanpa menunggu lock tidak
dibatasi apa pun dalam mode `server`; pakai `client` untuk itu. Entri
`initCommands` yang memasang `innodb_lock_wait_timeout` sendiri yang
berlaku (setelah kembali ke `client`, hanya `SET` yang penugasan
pertamanya memasang variabel itu untuk sesi, misalnya
`SET SESSION innodb_lock_wait_timeout = 7`). Atur mode di opsi
koneksi (`statement_timeout_mode`) atau dengan
`MySqlDriver(statementTimeoutMode:)`.

### Prepared statement di MySQL dan MariaDB
<!-- sha256:e5a7eeb3399d -->

Query dengan binding berjalan sebagai prepared statement di sisi server, dan
setiap koneksi pool menyimpan statement yang sudah di-prepare-nya, sehingga
query berikutnya dengan teks SQL yang sama berjalan tanpa di-prepare lagi.
Koneksi menyimpan paling banyak `DB_STATEMENT_CACHE_SIZE` statement (default
32; `statement_cache_size` di opsi koneksi, atau `?statement_cache_size=`
di `DB_URL`). Lewat dari itu, statement yang paling lama tidak dipakai
ditutup, dan SQL-nya di-prepare lagi saat muncul kembali. Nilainya harus
bilangan bulat minimal 1: nilai lain menghentikan boot untuk koneksi
default, dan menggagalkan koneksi lain saat pertama kali dipakai.

Hot path yang memakai lebih banyak statement berbeda daripada itu di satu
koneksi akan me-prepare-nya berulang-ulang, satu round trip setiap kali.
Cache yang lebih besar menghemat prepare itu, tetapi server menyimpan setiap
statement yang disimpan koneksi, dan `max_prepared_stmt_count` miliknya
(default 16.382 di MySQL dan MariaDB) menghitung statement setiap koneksi
dari setiap proses dan instance. Jumlah koneksi yang bisa terbuka sekaligus
(lihat [Operasional](operations.md#koneksi-database)) dikali
`DB_STATEMENT_CACHE_SIZE` harus tetap di bawahnya: 80 koneksi × 256 =
20.480 sudah melewati 16.382, dan server lalu menolak prepare baru dengan
error 1461. Default-nya tetap 32, jadi upgrade tidak mengubah apa pun.
Proyek baru punya `# DB_STATEMENT_CACHE_SIZE=128` di `.env.example`, yang
tetap di bawah batas default sampai 127 koneksi.

Dua pengaman:

- **Peringatan saat mulai.** Koneksi pertama sebuah pool membaca
  `max_prepared_stmt_count` sekali. Bila `DB_POOL_SIZE` ×
  `DB_STATEMENT_CACHE_SIZE` dari pool itu saja lebih dari seperempatnya,
  driver memberi peringatan sekali (lewat `onWarning`, standard error
  secara default) beserta angkanya. Tidak ada yang dikatakan bila variabel
  itu tidak bisa dibaca.
- **Ulangi saat mencapai batas.** Saat server menolak prepare dengan error
  1461, koneksi menutup separuh statement simpanannya yang paling lama
  tidak dipakai lalu me-prepare sekali lagi. Penolakan kedua sampai ke query
  sebagai `QueryException`.

Prepared statement milik database tempat ia di-prepare, jadi setelah `USE`
(dengan `DB.unprepared`) semuanya di-prepare lagi. Koneksi kembali ke pool
dengan database yang dipilih `USE`, dan request berikutnya yang mendapatkannya
membaca di sana: pilih lagi database semula sebelum pekerjaan selesai, atau
beri setiap database koneksinya sendiri di konfigurasi.

Server juga membaca teks statement menurut `sql_mode` yang berlaku saat ia
di-prepare (`PIPES_AS_CONCAT`, `ANSI_QUOTES`). Setelah `SET` untuk `sql_mode`
lewat `DB.unprepared` atau `DB.statement`, setiap statement di-prepare lagi.

MySQL menentukan tipe sebuah parameter dari kolom yang dibandingkan dengannya
pada saat statement di-prepare, dan tetap memakai tipe itu ketika proses lain
mengubah kolomnya. Statement yang disimpan di-prepare lagi paling lambat setelah
satu menit, jadi keadaan ini berlangsung **sampai satu menit setelah migrasi yang
mengubah kolom angka atau tanggal menjadi teks atau `BIT`** (`DECIMAL` menjadi
`VARCHAR`): selama itu `code <= ?` masih membandingkan angka, tanpa error, dan
`DELETE` bisa menghapus baris yang seharusnya tidak dihapus. Begitu pula
`? / price`, parameter yang dibagi kolom `DECIMAL`: hasilnya dibulatkan ke empat
desimal setelah perubahan apa pun pada tabelnya. Bila satu menit seperti itu
merugikan, hentikan aplikasi dan worker-nya selama migrasi tersebut. Selain itu,
angka yang lebih lebar atau `DATE` yang menjadi `DATETIME` tidak bermasalah, dan
MariaDB tidak berperilaku begini.

Untuk melihat biaya prepare, baca counter server dua kali saat ada trafik,
berjarak satu menit:

```sql
SHOW GLOBAL STATUS WHERE Variable_name IN
  ('Com_stmt_prepare', 'Com_stmt_execute', 'Prepared_stmt_count');
```

Selisih `Com_stmt_prepare` dibagi selisih `Com_stmt_execute` adalah porsi
eksekusi yang perlu prepare baru, dan `Prepared_stmt_count` adalah yang
disimpan server saat ini, dibandingkan dengan `max_prepared_stmt_count`.
Dengan `/metrics` aktif, setiap pool menghitung hal yang sama per nama
koneksi: `db_statement_prepares_total` (setiap prepare yang dikirimnya),
`db_statement_cache_misses_total` (query yang statement-nya tidak
tersimpan) dan `db_statement_cache_evictions_total` (statement yang ditutup
untuk memberi tempat), dengan label `connection` (`{connection="mysql"}`).
Setiap statement yang disimpan dan dipakai mengalami satu miss per menit karena
umurnya. Laju miss yang terus-menerus lebih tinggi dari itu, sementara `Prepared_stmt_count` jauh di bawah
batas menandakan cache yang lebih besar akan membantu.
`MySqlDriver(statementCacheSize:, metrics:)` mengatur keduanya bila Anda
membuat driver sendiri.

### Statement yang ditinggalkan transaksi di MySQL dan MariaDB
<!-- sha256:46aea656a70f -->

Transaksi, bersarang atau tidak, yang body-nya selesai saat masih ada
statement yang berjalan, karena kurang `await`, tetap utuh, sama seperti di
setiap database ([Query](#query)): yang berhasil memiliki semuanya, yang gagal
tidak memiliki apa pun. Statement itu berjalan menurut urutannya sebelum
`COMMIT` atau `RELEASE SAVEPOINT`. Bila satu gagal (misalnya kunci ganda, atau
nilai yang tidak bisa dikirim, seperti map yang berisi `NaN`), yang di
belakangnya tidak dikirim, level itu di-rollback, dan level itu melempar
error-nya. Bila body-nya melempar error, yang masih menunggu juga tidak dikirim.
Statement yang melakukan commit sendiri (`ALTER TABLE`, `TRUNCATE`) tetap
melakukannya di sini: rollback sesudahnya tidak membatalkan yang sebelumnya.

MySQL melanjutkan setelah sebagian besar error, dan begitu pula transaksinya
selama body-nya berjalan. Error yang ditunggu dan ditangkap oleh body tidak
dihitung, dan error yang datang selagi body masih menunggu hal lain hanya
sampai kepada yang menunggu statement-nya: sisanya di-commit. Jadi pakai
`await` pada setiap statement.

### Client PostgreSQL
<!-- sha256:d762595f250b -->

Query dan transaksi mencapai PostgreSQL lewat client yang menjadi bagian
dari Daravel. Client itu mengirim satu query utuh dalam satu write dan
membaca jawabannya sekali jalan, dengan CPU kira-kira setengah dari
`package:postgres`, client di 1.32 dan sebelumnya. Nilai, error
(`ServerException` dan subclass-nya), dan aturan pool-nya sama.
`package:postgres` tetap melayani `LISTEN` dan lock migrasi.

`DB_PGSQL_CLIENT=package` kembali ke `package:postgres` untuk semuanya
(`client` di opsi koneksi). Pakai untuk membandingkan bila Anda menemukan
perbedaan, dan mohon laporkan. Jangan dipakai seterusnya: beberapa batas waktu
milik client Daravel tidak ada di sana. Bila koneksi berhenti menjawab pada
`BEGIN` sebuah transaksi, client itu menunggu tanpa batas, dan
`DB_QUERY_TIMEOUT` tidak menolong.

Koneksi me-prepare sebuah statement dengan nama setelah statement itu
berjalan beberapa kali, dan sejak itu server tidak mem-parse atau
mendeskripsikannya lagi. Setiap koneksi menyimpan paling banyak
`DB_STATEMENT_CACHE_SIZE` statement (default 100); lewat dari itu, yang
paling lama tidak dipakai ditutup. Bisa ada satu lagi milik Daravel sendiri,
untuk [penulisan biasa](#apa-yang-disimpan-koneksi). `0` berarti tidak menyimpan
apa pun: setiap query di-parse saat datang, seperti sebelum 1.33. Kasus berikut
tidak perlu Anda pikirkan:

- **PgBouncer dan pooler lain.** Query berikutnya bisa sampai ke proses
  server yang lain, jadi di sana tidak ada yang disimpan. Daravel
  mengetahuinya sendiri: proses yang menjawab bukan proses yang membuka
  koneksinya.
- **Migrasi yang mengubah tabel selagi aplikasi berjalan.** Query pertama
  yang menemui perubahan itu di-prepare lagi lalu dijawab. Di dalam
  transaksi hal itu tidak mungkin, jadi query dengan `*` (kebanyakan query ORM
  memilikinya) tidak dijalankan dengan nama di sana. Bila *tipe* sebuah kolom
  berubah, transaksi yang membaca kolom itu dengan namanya, atau
  membandingkannya dengan nilai bertipe lama, masih bisa gagal satu kali di
  setiap isolate, dengan `0A000` atau error kelas `42`; transaksi berikutnya
  berjalan. Beberapa transaksi yang berjalan pada saat yang sama bisa gagal
  masing-masing satu kali. Nilai yang Anda tulis disimpan sesuai tipe kolom saat itu
  ([di bawah](#apa-yang-disimpan-koneksi)).
- **`DISCARD ALL`, `DEALLOCATE ALL`.** Koneksi me-prepare lagi.
- **Tabel sementara, atau `CREATE`, `ALTER`, atau `DROP` apa pun dari aplikasi.**
  Statement yang disimpan membaca tabel yang ditunjuk namanya saat itu, sama
  seperti statement baru, juga setelah rollback.
- **Tanggal yang ditulis sebagai kata** di dalam SQL, misalnya `at >= 'today'`
  atau `'now'`. Server membacanya saat me-prepare statement, jadi statement
  seperti itu tidak pernah disimpan. (`now()` dan `CURRENT_DATE` dibaca setiap
  kali berjalan.)
- **`search_path`, role, atau zona waktu yang lain.** Skema milik tenant lain
  bisa punya tipe yang berbeda. Karena itu sisa transaksi tidak menjalankan
  apa pun dengan nama setelah `SET LOCAL search_path`, `SET LOCAL ROLE`,
  `SET LOCAL TIME ZONE`, `set_config` untuk salah satunya, blok `DO`, `CALL`,
  atau `SELECT` dengan fungsi yang tidak dikenal Daravel, misalnya
  `SELECT use_tenant('a')`. Pengaturan yang tidak ada hubungannya dengan nama
  (`SET LOCAL statement_timeout`, `set_config('app.tenant_id', …)`) tidak
  mengubah apa pun. Yang tidak terlihat: trigger, atau fungsi di dalam `UPDATE`
  atau di balik view, yang mengganti `search_path`. Isi
  `DB_STATEMENT_CACHE_SIZE=0` bila Anda memakainya.

#### Apa yang disimpan koneksi
<!-- sha256:2aa7beb34882 -->

PostgreSQL menentukan tipe setiap parameter saat me-prepare statement, lalu
memegangnya terus. Teks yang dikirim untuk kolom `integer` yang sejak itu
dijadikan `varchar` oleh migrasi akan kehilangan nol di depannya. Karena itu
statement hanya dijalankan dengan nama bila nilainya diteruskan apa adanya oleh
tipe itu, juga bila kolomnya sejak itu menjadi lebih lebar:

| Kolom | Dengan nama untuk |
|---|---|
| `bigint`, `integer`, `smallint`, `numeric` | `int` |
| `text`, `varchar` | `String`, `int` |
| `json` | `String` |
| `boolean` | `bool` |
| `timestamp`, `timestamptz` | `DateTime`, atau teks seperti `2026-01-02 15:30:00` |
| `date` | teks seperti `2026-01-02` |
| `uuid` | teks huruf kecil, lengkap dengan tanda hubungnya |

Pasangan lain di-parse setiap kali, seperti sebelum 1.33: teks untuk angka
(`'5'`, `'9.99'`), `double`, `DateTime` untuk `date`, teks dengan offset untuk
timestamp, `jsonb`, `char(n)`, `time`, `bytea`, enum PostgreSQL, array. Yang
bertambah hanya waktu server, hasilnya tetap benar. Satu nilai seperti itu sudah
cukup untuk seluruh statement; `null` cocok di mana saja. Jadi, berikan id
sebagai `int`.

Statement buatan Anda sendiri yang menyebut satu parameter dua kali juga
di-parse setiap kali: di `CASE WHEN price > $1 THEN $1 / 2 END`, tipe kolom
menentukan cara pembagiannya dihitung. Query builder tidak pernah menulis yang
seperti itu, dan setiap `?` atau `:name` di `DB.select` adalah parameter
tersendiri.

Ada perubahan dari proses lain, selagi aplikasi berjalan, yang tidak memunculkan
error dan tidak terlihat oleh statement yang disimpan. Statement itu di-prepare
lagi paling lambat setelah satu menit, jadi keadaan ini berlangsung **sampai satu
menit setelah migrasi yang**

- mempersempit kolom atau memberinya jenis tipe lain: `timestamp` menjadi `date`,
  `numeric` menjadi `integer`, `json` menjadi `jsonb` atau `text`, `text` menjadi
  `jsonb`, `citext`, atau array. Statement yang disimpan membandingkan dan
  menghitung dengan tipe lama: `at < $1` pada kolom yang kini `date` masih melihat jam dari
  `DateTime`-nya, sehingga `DELETE` bisa menghapus satu hari terlalu banyak.
- membuat tabel di skema yang letaknya lebih awal di `search_path` daripada skema
  yang sudah punya tabel bernama sama. Statement yang disimpan membaca tabel yang belakangan,
  dan juga menulis ke sana: baris dari sebuah `INSERT` tidak ada di tabel yang
  baru.

Statement tersimpan yang sudah dijalankan sebuah transaksi tidak di-prepare lagi
sebelum transaksi itu berakhir: transaksi yang lebih lama berjalan terus seperti
sejak awal.

Bila satu menit seperti itu merugikan, hentikan aplikasi dan worker-nya selama
migrasi tersebut, atau jalankan dengan `DB_STATEMENT_CACHE_SIZE=0` sampai migrasi
selesai.

PostgreSQL sendiri beralih ke satu rencana untuk semua nilai (*generic plan*)
setelah statement yang disimpan berjalan lima kali, dan untuk nilai yang
jarang di tabelnya rencana seperti itu bisa seratus kali lebih lama. Karena
itu koneksi yang menyimpan statement mengatur `plan_cache_mode` ke
`force_custom_plan` untuk session-nya (PostgreSQL 12 ke atas): setiap kali
berjalan, statement direncanakan untuk nilai yang sedang dipakai, sama seperti
tanpa statement yang disimpan. `plan_cache_mode` yang Anda atur untuk role
atau database-nya tetap berlaku.

Penulisan biasa adalah pengecualiannya: nilainya tidak berpengaruh pada cara
menjalankannya, dan bagi server merencanakannya kira-kira semahal
menjalankannya. Karena itu penulisan seperti ini dikirim dengan
`plan_cache_mode` bernilai `auto`, yaitu default PostgreSQL, hanya untuk
penulisan itu sendiri; pengaturannya berakhir bersamanya, juga bila ia gagal. Ini
berlaku di luar transaksi, dalam bentuk yang ditulis query builder dan model,
untuk

- `INSERT` berisi nilai, satu baris atau beberapa, tanpa `ON CONFLICT`,
- `UPDATE` atau `DELETE` yang syaratnya hanya primary key dengan satu nilai.
  Apakah kolom itu memang primary key, ditanyakan ke server satu kali untuk
  setiap statement. Tabel yang diwarisi tabel lain (`INHERITS`) tidak termasuk,
  karena primary key-nya tidak berlaku di tabel-tabel itu.

Yang dipicu oleh penulisan itu juga berjalan dengan `auto`: pemeriksaan foreign
key, dan query di dalam trigger. Setelah lima kali berjalan, PostgreSQL
memutuskan menurut perkiraannya apakah satu rencana untuk semua nilai sudah
cukup. Bila trigger Anda memerlukan rencana untuk setiap nilai, berikan
pengaturannya pada fungsinya:
`ALTER FUNCTION my_trigger() SET plan_cache_mode = force_custom_plan`. Fungsi yang
membaca pengaturan itu lalu mengembalikannya dengan `set_config(..., false)`
membuat seluruh sesi tetap pada `auto`; klausa ini tidak, begitu pula
`SET LOCAL`. Log server
dan `pg_stat_statements` menampilkan `set_config` di depan setiap penulisan
seperti itu.

Transaksi driver yang body-nya selesai saat masih ada statement yang berjalan
tetap utuh: yang berhasil memiliki semuanya, yang gagal tidak memiliki apa
pun. Statement itu berjalan menurut urutannya sebelum `COMMIT`; bila satu
gagal, yang di belakangnya tidak dikirim, semuanya di-rollback, dan
transaksinya melempar error. Ada satu error yang hanya disampaikan kepada
yang menunggu statement-nya, jadi pakai `await` pada setiap statement: error
dari statement yang gagal sebelum dikirim (nilai yang tidak punya tipe di
PostgreSQL, batas waktu yang lewat di antrean) selagi body-nya masih berjalan.
`DB_PGSQL_CLIENT=package` tidak menyampaikan error seperti itu kepada
transaksinya, dan melakukan commit atas sisanya. (`DB.transaction` menolak
query yang datang terlambat, lihat [Query](#query).)

`BEGIN` dan `SAVEPOINT` dikirim ke server bersama statement pertama
sesudahnya, dan `RELEASE SAVEPOINT` bersama statement berikutnya, jadi
ketiganya tidak butuh perjalanan bolak-balik sendiri. `DB.transaction` tetap
mengambil koneksinya di awal: server yang tidak bisa dihubungi menjadi error
sebelum body-nya berjalan. Yang mungkin Anda lihat:

- `now()` dan `CURRENT_TIMESTAMP` adalah waktu statement pertama, bukan waktu
  `DB.transaction` dipanggil.
- Transaksi tanpa statement tidak mengirim apa pun. Event-nya tetap dikirim
  dan callback `afterCommit`-nya tetap berjalan seperti biasa.
- Transaksi yang menunggu sebelum statement pertamanya belum dianggap idle
  oleh server, jadi `idle_in_transaction_session_timeout` dihitung dari situ.
- Bila server menolak salah satu dari ketiganya, statement yang dikirim
  bersamanya melempar error itu. Tidak ada lagi dari transaksi itu yang
  dikirim, semuanya di-rollback, dan `DB.transaction` terluar melempar error
  walaupun sebuah body sudah menangkapnya.

Isolation level (`SET TRANSACTION ISOLATION LEVEL …`), `SET LOCAL`, dan
advisory lock tetap bisa menjadi statement pertama, seperti sebelumnya.

### Query baca pendek yang berbagi koneksi
<!-- sha256:fa2afe57e3b5 -->

Saat semua koneksi di pool terpakai, sebuah query menunggu sampai ada yang
bebas. Dengan `DB_PGSQL_SHARED_READS=8`, query baca yang pendek tidak perlu
menunggu itu: sampai delapan query memakai satu koneksi. Query yang datang
selagi server bekerja dikirim bersama dalam satu write, dan masing-masing tetap
mendapat jawabannya sendiri atau error-nya sendiri.

Dengan [engine native](deployment.md#engine-http-native-eksperimental)
(`DARAVEL_ENGINE=native`), default-nya `8`, di setiap proses yang memakai
setelan itu, termasuk queue worker. Angka yang Anda isi sendiri selalu menang,
dan `0` memberi setiap query koneksinya sendiri. Ini juga berlaku untuk koneksi
yang Anda buat sendiri dengan `ConnectionConfig.fromUrl`, kecuali URL-nya
menyebut angkanya sendiri (`?shared_reads=0`). Dengan `dart:io` fitur ini mati
sampai Anda mengisi angkanya. `dartisan doctor` menunjukkan mana yang berlaku
untuk koneksi default.
CPU dan waktu hanya dihemat bila banyak query baca pendek datang bersamaan:

| Aplikasi Anda | `DB_PGSQL_SHARED_READS=8` |
|---|---|
| Request bersamaan lebih banyak dari koneksi di pool (di atas sekitar 16 per isolate dengan pool 10), kebanyakan query baca pendek | untung. Dalam pengujian kami dengan 64 request bersamaan, satu isolate memakai CPU 19 sampai 25 % lebih sedikit, waktu jawab median 22 sampai 26 % lebih singkat, dan 24 sampai 32 % lebih banyak request terlayani; 1 % yang paling lambat tidak menjadi lebih cepat, dan untuk halaman berisi 50 malah lebih lama (setelah 24 ms, bukan 18). Dengan 256 request bersamaan, CPU-nya 13 sampai 20 % lebih sedikit |
| Request bersamaan sebanyak koneksi, atau sedikit lebih | tetap sama: koneksi yang bebas selalu dipakai lebih dulu |
| Penulisan, transaksi, laporan panjang, hasil yang besar | tetap sama: masing-masing mendapat koneksi sendiri, seperti biasa |
| `DB_PGSQL_CLIENT=package` | tetap sama: tidak ada yang berbagi |

Hanya query yang tampak aman yang berbagi: satu `SELECT` biasa di luar
transaksi, tanpa `FOR UPDATE` atau `FOR SHARE`, `WITH`, atau komentar, dan
tanpa memanggil fungsi selain fungsi PostgreSQL yang sudah dikenal seperti `count` atau
`lower`. Query itu juga harus terbukti pendek: pertama kali ia berjalan
sendiri, dan sendiri lagi selama satu detik setelah ia berjalan lama (lebih
dari 100 ms, atau dua kali lebih dari 10 ms) atau memberi lebih dari 64 KB.
Yang lain berjalan seolah setelan ini mati. Query baca biasa buatan query
builder selalu dipahami; SQL yang ditulis sendiri sering tidak, misalnya alias
tanpa `AS`, `CAST(a AS int)` (tulis `a::int`), atau `date '2026-01-01'`, dan
query seperti itu berjalan sendiri. Row-level security dengan `set_config` aman: koneksi yang setelannya berubah tidak pernah dibagi.

Daravel hanya membaca teks query-nya. Fungsi di balik view, operator, cast,
atau `row.function` tidak terlihat olehnya. Ia juga tidak tahu bahwa `lower(id)`
adalah fungsi Anda sendiri bila Anda membuat `lower(integer)` di samping milik
PostgreSQL. Isi `DB_PGSQL_SHARED_READS=0` bila lewat salah satu jalan itu query Anda
mencapai fungsi buatan sendiri yang menulis, mengambil lock, atau mengubah
setelan (fungsi `VOLATILE`). Policy row-level security juga tidak ada di dalam
teks query: isi `0` juga bila salah satunya memanggil fungsi seperti itu, karena
query baca yang dijalankan sekali lagi akan memanggilnya sekali lagi.

Harganya: koneksi yang bermasalah membawa lebih dari satu query baca:

| Yang terjadi, dengan 64 pembaca | Mati | `8` |
|---|---|---|
| Server mengakhiri koneksi (`pg_terminate_backend`, restart, failover yang berhenti dengan rapi), 125 kali | 82 query baca gagal | 15 query baca gagal |
| Satu koneksi macet atau terputus tanpa pamit (karena jaringan, server yang crash, atau pooler yang menutupnya) | 1 query baca gagal | sampai 8 query baca gagal |

Pada kasus pertama PostgreSQL berpamitan, dan dari situ diketahui query mana
yang belum mulai ia eksekusi (mungkin sudah ia rencanakan). Query itu
dijalankan sekali lagi, di koneksinya sendiri dan dalam sisa waktunya;
`db_pool_reads_sent_again_total` menghitungnya. Pada kasus
kedua tidak ada yang memberi tahu apakah sebuah query sudah berjalan, dan
sebuah `SELECT` bisa menulis tanpa terlihat (misalnya lewat view yang memanggil
fungsi). Jadi Daravel tidak mengirimnya lagi, dan Anda mendapat error-nya.
Bila setelan ini mati, tidak ada query baca yang dikirim lagi.

Dua hal lagi yang perlu diketahui:

- Query baca yang tadinya pendek bisa saja kali ini lambat, karena nilainya lain
  atau tertahan lock. Setelah 50 ms, bila statement di koneksi lain selesai
  dalam waktu kurang dari setengah waktu yang sudah ia habiskan, ia dibatalkan.
  Yang sudah dikirim di belakangnya mendapat jawabannya, yang belum dikirim
  pindah ke koneksi lain, dan yang lambat dijalankan sekali lagi: di koneksi yang
  sama, setelah mereka dan sendirian, dalam sisa waktunya. Beberapa query lambat
  di satu koneksi berjalan bergantian. Bila server sedang lambat untuk semua,
  tidak ada yang dibatalkan, dan setelah 20 yang pertama tidak pernah lebih dari
  satu di antara lima puluh. Apa
  pun yang sudah dilakukan query yang dibatalkan itu diurungkan oleh PostgreSQL. Query yang
  lambat itu selesai sedikit lebih lama, log PostgreSQL mencatat
  `canceling statement due to user request`, dan
  `db_pool_reads_sent_again_total` menghitungnya.
- Query baca yang melewati batas waktunya dibatalkan di server hanya bila ia
  sendirian. Bila tidak, pemanggilnya mendapat error tepat pada batas waktunya,
  jawabannya dibuang, dan server menyelesaikan query itu.

Transaksi tidak menunggu lebih lama karenanya: begitu ada transaksi yang
menunggu, satu koneksi tidak menerima query baca baru (dan satu lagi, bila
sebuah query baca di koneksi itu tertahan lock) sampai transaksi itu
mendapatkannya.

MySQL dan MariaDB punya setelan sendiri yang cara kerjanya berbeda:
[Query baca pendek dalam satu write di MySQL dan MariaDB](#query-baca-pendek-dalam-satu-write-di-mysql-dan-mariadb).

### Query baca pendek dalam satu write di MySQL dan MariaDB
<!-- sha256:ff583ab80e17 -->

Dengan `DB_MYSQL_SHARED_READS=8`, query baca pendek yang menunggu koneksi
dikirim bersama: query yang mendapat koneksi membawa sampai tujuh query lain
dalam satu write. Hasilnya dibagikan setelah semua jawaban tiba. Seperti di
PostgreSQL, default-nya `8` dengan `DARAVEL_ENGINE=native`, angka yang Anda isi
sendiri selalu menang, dan dengan `dart:io` fitur ini mati. Ia membantu hanya
bila query baca pendek yang datang bersamaan lebih banyak dari koneksi di pool. Selama ada koneksi yang bebas,
tidak ada yang berubah. Dalam pengujian kami dengan 64 request sekaligus, pool
berisi 10, dan MySQL 8.4, satu isolate memakai CPU 27 sampai 31 % lebih sedikit
untuk satu record beserta penulisnya dan melayani 37 sampai 48 % lebih banyak
request, dan 12 sampai 15 % lebih sedikit untuk satu halaman berisi 50 dengan
13 sampai 18 % lebih banyak. 1 % yang paling lambat tidak menjadi lebih cepat,
dan untuk halaman itu sampai 2 ms lebih lama.

Seperti di PostgreSQL, yang berbagi hanya satu `SELECT` biasa di luar
transaksi, tanpa `FOR UPDATE`, `WITH`, atau komentar, tanpa memanggil fungsi
selain fungsi yang sudah dikenal, dan hanya bila sebelumnya ia pendek: di sini
query berjalan sendiri bila server butuh lebih dari setengah milidetik
untuknya. Query itu juga harus memakai binding, dan statement-nya harus sudah
di-prepare di koneksi itu: aplikasi dengan statement berbeda yang lebih banyak
dari `DB_STATEMENT_CACHE_SIZE` mendapat untung lebih sedikit. Yang lain
berjalan seolah setelan ini mati. Daravel tidak melihat fungsi di balik view:
isi `DB_MYSQL_SHARED_READS=0` bila query Anda mencapai fungsi buatan sendiri yang
menulis, mengambil lock, atau mengubah setelan.

Harganya:

- Koneksi yang putus menggagalkan semua query baca di atasnya, sampai delapan,
  bukan satu, dan Daravel tidak mengirim satu pun lagi: MySQL tidak memberi
  tahu mana yang sudah mulai ia jalankan. Begitu juga saat server di-restart
  atau berpindah karena failover.
- Migrasi yang mengubah kolom tabel di server yang sedang melayani bisa
  menggagalkan query baca yang sedang di jalan, sekali untuk setiap koneksi dan
  sampai delapan setiap kalinya. Koneksinya ditutup, dan query baca berikutnya
  membuka yang baru.
- Query baca yang pendek menunggu yang paling lambat di antara yang dikirim
  bersamanya. Setelah 50 ms, bila statement di tempat lain selesai dalam waktu
  kurang dari setengah waktu yang sudah dihabiskan query itu, Daravel
  menghentikannya dengan `KILL QUERY`, yang juga mengurungkan perubahannya
  (kecuali di tabel MyISAM), lalu menjalankannya sekali lagi: di koneksi yang
  sama, setelah yang lain dan sendirian. Bila MariaDB tidak mengatakan query mana
  yang dihentikannya, semua yang dijawab sesudah `KILL` itu dijalankan sekali
  lagi, karena query baca yang dihentikan saat masih direncanakan kadang
  dijawabnya dengan hasil kosong, atau hitungan 0, bukan dengan error. Begitu
  juga query baca yang diakhiri `DB_QUERY_TIMEOUT` dengan cara itu, bila masih
  ada waktu. Seperti di PostgreSQL, hanya sedikit query yang dihentikan, dan
  tidak ada bila server sedang lambat untuk semua.
  `db_pool_reads_sent_again_total` menghitungnya.
- Server database yang tidak punya sisa CPU bisa menjadi lebih lambat karenanya.
  Dalam satu pengujian aplikasi di server dengan dua core yang sibuk, di
  samping lima query berdurasi 2 ms sekaligus, 5 % query baca pendek yang paling
  lambat datang setelah 13 sampai 15 ms, bukan 6, dan 12 % lebih sedikit yang
  dilayani. Dalam pengujian berikutnya, hanya driver-nya dengan beban yang sama,
  5 % yang paling lambat datang paling banyak 7 % lebih lama, dan 13 sampai 60 %
  lebih banyak yang dilayani. Ukurlah di server Anda, dan isi `0` bila ternyata
  rugi. Bila masih ada core yang bebas, 5 % yang paling lambat tidak datang
  lebih lama daripada tanpa setelan ini.
- Query baca yang melewati batas waktunya dihentikan di server hanya bila ia
  sendirian. Bila tidak, pemanggilnya mendapat error tepat pada batas waktunya,
  dan server menyelesaikan query itu.

Di ujung lain harus ada MySQL atau MariaDB itu sendiri:

| Di antara Daravel dan database | `DB_MYSQL_SHARED_READS` |
|---|---|
| ProxySQL, MaxScale | ditolak: keduanya tidak menjawab beberapa command dalam satu write secara berurutan |
| Amazon Aurora | ditolak: belum dicoba |
| Amazon RDS Proxy | belum dicoba; isi `DB_MYSQL_SHARED_READS=0` |

Daravel memeriksanya di setiap koneksi baru. Bila koneksi pertama tidak lolos
dan angkanya Anda isi sendiri, koneksi gagal dengan `ConfigException` yang
menyebut alasannya. Bila koneksi berikutnya yang tidak lolos, misalnya setelah
failover, sebuah peringatan dicatat dan sejak itu setiap query mendapat koneksi
sendiri; tidak ada query yang gagal karena pemeriksaan ini. Default dari engine native mengalah tanpa error dan tanpa peringatan;
ProxySQL mencatat satu `Unexpected packet from client` di log-nya untuk setiap
pool yang dibuka.

### Cara PostgreSQL boleh meminta password
<!-- sha256:7dc77f87b4be -->

Server yang memilih cara client login, jadi siapa pun yang menjawab
menggantikannya ikut memilih. Karena itu Daravel mengirim password apa
adanya (clear text) hanya lewat TLS, ke alamat loopback (`localhost`,
`127.0.0.1`, `::1`), atau lewat Unix socket. Di tempat lain koneksinya
berakhir dengan error yang menyebut dua jalan keluar: TLS, atau
`DB_REQUIRE_AUTH=password` untuk jaringan yang Anda percaya.

Aturan itu menjaga password dari orang yang menyadap jaringan.
`DB_SSLMODE=require` tidak menjaganya dari orang yang berada di antara Anda
dan server lalu menjawab menggantikannya: mode itu mengenkripsi tanpa
memeriksa sertifikat, jadi server palsu bisa meminta password apa adanya dan
mendapatkannya. `DB_SSLMODE=verify-full` melindungi dari hal itu, begitu juga
`DB_REQUIRE_AUTH=scram-sha-256`, tetapi hanya untuk password-nya.

`DB_REQUIRE_AUTH` (atau `?require_auth=` di `DB_URL`) menyebut cara login
yang Anda terima, dipisahkan koma, seperti `require_auth` milik libpq:

```ini
DB_REQUIRE_AUTH=scram-sha-256
```

| Nama | Server |
|---|---|
| `scram-sha-256` | membuktikan bahwa ia juga tahu password-nya, dan tidak dikirimi password itu. Default PostgreSQL sejak 14 |
| `md5` | menerima sebuah digest, tidak membuktikan apa pun, dan siapa pun yang membaca digest itu bisa mencoba banyak password terhadapnya dengan cepat. PostgreSQL sendiri tidak menganjurkannya |
| `password` | menerima password itu sendiri |
| `none` | tidak meminta apa pun (`trust`, atau sertifikat client) |

Cara lain mengakhiri koneksi sebelum password dipakai. Bila tidak diisi,
`md5` masih diterima, jadi sebutkan `scram-sha-256` di mana pun server Anda
memilikinya. Semua ini tidak menyembunyikan query dan barisnya; TLS yang
melakukannya.

Aturan ini berlaku untuk setiap koneksi ke PostgreSQL, termasuk milik
`LISTEN` dan lock migrasi. `DB_PGSQL_CLIENT=package` tidak memiliki satu pun:
ia menjawab apa saja yang diminta, dan tidak mau dijalankan bersama
`DB_REQUIRE_AUTH`.

## Migrasi
<!-- sha256:fac930a5995f -->

<!-- include: packages/daravel/test/docs/guide_examples_test.dart#migration -->
```dart
final class CreatePostsTable extends Migration {
  const CreatePostsTable();

  @override
  String get name => '2026_01_01_000000_create_posts_table';

  @override
  Future<void> up(SchemaBuilder schema) => schema.create('posts', (table) {
    table.id();
    table.string('title');
    table.text('body').nullable();
    table.boolean('published').defaultTo(false);
    table.timestamps();
  });

  @override
  Future<void> down(SchemaBuilder schema) => schema.dropIfExists('posts');
}
```
<!-- /include -->

Migrasi dicantumkan di `bootstrap/migrations.dart` dan dicatat di tabel
`migrations` dari Laravel (`id`, `migration`, `batch`), sehingga aplikasi
Laravel dan aplikasi Daravel bisa berbagi satu catatan. Command: `migrate`,
`migrate:status`, `migrate:rollback`, `migrate:reset`, `migrate:fresh`,
`db:seed`. Setiap migrasi berjalan di dalam transaksi bersama baris
`migrations`-nya, kecuali migrasi itu meng-override
`bool get withinTransaction` dengan false (`$withinTransaction` dari
Laravel).

`migrate:rollback` membatalkan batch terakhir, dengan `--step=N` N migrasi
terakhir, dan `migrate:reset` semuanya. `--step` mulai dari batch terakhir dan di
dalamnya mengikuti urutan nama, seperti di Laravel. Tabelnya terhapus bersama
barisnya, termasuk `users`. Dua hal tetap ada:

- **Migrasi yang tercatat tetapi tidak ada di `withMigrations()`**, misalnya
  milik aplikasi Laravel di database yang sama. Command menyebutnya di stderr
  (`Migration not found`) lalu melanjutkan ke migrasi berikutnya.
- **Tabel yang mungkin milik Laravel**: `personal_access_tokens`, `features`,
  `cache`, `cache_locks`, `jobs`, `job_batches`, `failed_jobs`, `notifications`,
  `sessions`, `activity_log`, dan `media`. Tabel ini dihapus hanya bila kosong
  dan `migrations` tidak mencatat migrasi lain yang, menurut namanya, membuat tabel itu, seperti
  `..._create_jobs_table` dari Laravel: Laravel tidak akan membuatnya lagi. Bila
  tidak dihapus, stderr menyebut perintah untuk menghapusnya. `sessions`
  juga tetap ada di project buatan `dartisan new`, sebab `create_users_table` di
  sana bernama sama dengan migrasi yang membuat `sessions` di Laravel. `migrate`
  berikutnya memakai tabel itu apa adanya.

Di PostgreSQL `Schema.drop` dan `dropIfExists` ditolak selama ada view atau foreign key
tabel lain yang membutuhkan tabel itu, seperti di Laravel. Rollback yang
menemuinya tidak mengubah apa pun, kecuali bila migrasinya berjalan di luar transaksi
(`withinTransaction => false`): yang sudah dikerjakan sebelumnya tetap terjadi. Hapus dulu
yang membutuhkannya, atau tulis sendiri `DROP TABLE ... CASCADE`.

`migrate:fresh` menghapus semua tabel, juga milik aplikasi Laravel di database yang sama.
Di PostgreSQL semuanya terhapus atau tidak satu pun, beserta view yang membutuhkannya;
tabel bernama `spatial_ref_sys`, milik PostGIS, tetap ada.

Di PostgreSQL dan SQLite, migrasi yang gagal tidak meninggalkan apa pun. MySQL
dan MariaDB melakukan commit pada setiap `CREATE`, `ALTER`, `DROP`, dan
`TRUNCATE`, dan sesudahnya tidak ada transaksi yang terbuka. Migrasi yang gagal
setelah itu meninggalkan tabelnya dan tidak tercatat, sehingga `migrate`
berikutnya berhenti di tabel yang sudah ada: batalkan perubahan itu dengan
tangan, dan isi setiap migrasi dengan satu perubahan skema saja. Baris yang
ditulis setelah statement itu juga tetap ada, sampai `DB.transaction`
berikutnya: transaksi dibuka kembali di sana, dan kegagalan membatalkan semua
yang terjadi sejak titik itu. Jadi, tulis baris milik tabel baru di dalam
`DB.transaction`. Migrasi yang hanya mengubah data tetap dibatalkan seluruhnya
di sana, sedangkan Laravel, yang tidak membuka transaksi untuk migrasi di
MySQL, menyimpan separuh pertamanya.

`DB.transaction` masih gagal dengan `SAVEPOINT ... does not exist` (1305) di
MySQL dan MariaDB bila didahului salah satu dari ini: skrip `DB.unprepared`,
`CALL`, `LOCK TABLES` atau `FLUSH`, `COMMIT` atau `ROLLBACK` yang Anda tulis
sendiri, `SET autocommit`, atau `CREATE`, `ALTER`, atau `DROP` yang gagal dan
error-nya Anda tangkap; di MySQL juga `CREATE` atau `DROP` untuk trigger,
procedure, function, atau event. Error itu muncul setiap kali Daravel tidak bisa
memastikan bahwa hanya statement seperti itu yang mengakhiri transaksinya. Untuk
skrip, procedure, atau trigger,
beri migrasinya `bool get withinTransaction => false`.

Di luar migrasi, isi `DB.transaction` yang mengirim `COMMIT` atau `ROLLBACK`
sebagai SQL, juga di dalam skrip, sudah mengakhiri transaksinya di MySQL,
MariaDB, dan PostgreSQL. Statement berikutnya gagal dan tidak dikirim, kecuali
bila itu `START TRANSACTION` atau `BEGIN` di MySQL dan MariaDB. Di PostgreSQL
hanya skrip yang sama yang bisa memulai transaksi baru (`COMMIT; BEGIN`), dan
tanpa itu `DB.transaction`-nya ikut gagal. Untuk commit, biarkan isinya selesai;
untuk rollback, lempar exception
([Mengakhiri transaksi dengan SQL](#mengakhiri-transaksi-dengan-sql)).

Hanya satu proses pada satu waktu yang memigrasi sebuah database. `migrate`,
`migrate:rollback`, `migrate:reset`, dan `migrate:fresh` memegang lock
database dari awal sampai akhir. Jadi bila dua rilis mulai bersamaan, atau
setiap container menjalankan `migrate` saat start, yang kedua menunggu lalu
mendapati tidak ada lagi yang perlu dimigrasi. Ia menunggu paling lama
`DB_MIGRATION_LOCK_TIMEOUT` detik (60); setelah itu command gagal dengan exit
code 1 tanpa mengubah apa pun. Beri nilai yang lebih lama dari migrasi
terpanjang Anda, `0` untuk langsung gagal, atau `off` untuk tanpa lock. Di
kode, lock ini ada di `Migrator`; `migrator.locked(...)` menahannya di antara
beberapa langkah. Seeding (`--seed`) berjalan setelah lock dilepas.

| Database | Lock-nya |
| --- | --- |
| PostgreSQL | Advisory lock (`pg_try_advisory_xact_lock`) dalam transaksi yang tetap terbuka dan diam, di koneksinya sendiri, satu key per schema |
| MySQL, MariaDB | `GET_LOCK` di koneksinya sendiri, satu nama per database |
| SQLite | Lock eksklusif pada berkas kosong di sebelah database, `database.sqlite-migrate`, yang tetap ada di sana; database in-memory tidak memerlukannya |

- Di PostgreSQL, aplikasi atau tenant yang berbagi satu database dengan schema
  masing-masing (`DB_SEARCH_PATH`) bisa bermigrasi bersamaan. Yang menentukan
  adalah schema tempat tabel `migrations` dibuat, yaitu schema pertama di
  search path yang memang ada.
- Di SQLite, setiap user yang menjalankan migrasi harus bisa menulis ke
  `database.sqlite-migrate` dan ke direktorinya. Bila tidak bisa, command
  ditolak dan pesannya menyebut berkas itu; penyebab yang umum adalah berkas
  yang ditinggalkan `root`.
- Koneksi lock ini di luar `DB_POOL_SIZE`: migrasi tetap berjalan dengan pool
  berisi satu koneksi, dan server harus menerima satu koneksi tambahan.
- Proses yang di-kill tidak meninggalkan lock: lock berakhir bersama
  koneksinya. Namun server mungkin masih menjalankan statement terakhir dari
  proses itu; periksa dulu sebelum mengulang `CREATE INDEX` yang lama.
- Host yang tiba-tiba hilang (listrik atau jaringan mati) tidak menutup
  koneksinya. PostgreSQL, MySQL, dan MariaDB mengakhiri lock setelah lima
  menit tidak mendengar apa pun; proses yang masih hidup memberi kabar setiap
  30 detik. Migrasi yang menghitung selama lima menit tanpa meng-await apa
  pun juga dianggap diam: command lalu berhenti sebelum migrasi berikutnya.
- Bila koneksi lock putus di tengah migrasi, migrasi itu diselesaikan dan
  command berhenti sebelum migrasi berikutnya. Rilis lain yang mendapat lock
  itu sementara migrasi masih berjalan akan menunggu sampai selesai, paling
  lama `DB_MIGRATION_LOCK_TIMEOUT` detik, lalu melewatinya dan mencetak
  `Skipped:` beserta namanya. Ini tidak berlaku untuk migrasi dengan
  `withinTransaction` false: rilis lain bisa menjalankannya untuk kedua
  kalinya, jadi tulislah agar aman dijalankan dua kali (`IF NOT EXISTS`).
- PgBouncer dalam mode transaction aman, karena lock-nya milik transaksi,
  bukan milik sesi; `idle_transaction_timeout`-nya, bila diisi, harus lebih
  lama dari migrasi Anda. Pool-nya perlu dua koneksi server untuk setiap
  rilis yang bermigrasi, satu untuk lock dan satu untuk migrasi, serta satu
  lagi untuk setiap rilis yang menunggu: sepuluh tenant dengan schema
  masing-masing yang bermigrasi bersamaan memerlukan dua puluh. Bila hanya
  ada satu, `migrate` gagal dalam 10 detik (dalam mode session setelah
  `DB_MIGRATION_LOCK_TIMEOUT`) tanpa mengubah apa pun:
  naikkan `default_pool_size`, jalankan migrasi langsung ke PostgreSQL, atau
  set `DB_MIGRATION_LOCK_TIMEOUT=off`. Dalam mode statement tidak ada
  transaksi yang bisa berjalan, termasuk milik lock ini: jalankan migrasi
  langsung ke PostgreSQL, tidak lewat PgBouncer.
- `GET_LOCK` hanya dikenal oleh satu server: jalankan migrasi lewat satu node
  cluster Galera. Cluster yang menolaknya (`pxc_strict_mode=ENFORCING`)
  memerlukan `off`. Jalankan migrasi ke server primary, jangan ke read
  replica: replica punya lock sendiri.

`migrate --isolated` di Laravel bersifat opsional, hanya mencakup `migrate`,
menyimpan lock-nya di cache (yang harus dipakai bersama oleh semua server)
paling lama satu jam, dan command kedua langsung selesai dengan status sukses
padahal yang pertama masih bekerja.

Di SQLite, perubahan yang tidak bisa dilakukan `ALTER TABLE` (`change()`,
kolom unique atau foreign key baru, ...) membangun ulang tabel: Daravel
menyalin baris ke samping, menghapus tabel, membuatnya lagi, lalu
menyalin barisnya kembali. Saat foreign key aktif, menghapus tabel
menjalankan aksi `ON DELETE` milik tabel yang merujuknya, jadi rebuild
mematikan foreign key selama berjalan, seperti yang dijelaskan halaman
ALTER TABLE SQLite, dan hanya mempertahankan hasilnya bila
`PRAGMA foreign_key_check` tidak melaporkan pelanggaran baru. SQLite tidak
bisa mematikan foreign key di dalam transaksi. Di sana, rebuild tabel yang
dirujuk tabel lain dengan `ON DELETE CASCADE`, `SET NULL`, atau
`SET DEFAULT`, selagi tabel itu punya baris dengan key, gagal dengan
`StateError` dan tidak mengubah apa pun. Beri migrasi seperti itu
`bool get withinTransaction => false` agar berjalan di luar transaksi.
Test `refreshDatabase` dari `daravel_test` (`db.test`) juga berjalan di
dalam transaksi: test yang membangun ulang tabel induk yang anaknya punya
baris dengan aksi `ON DELETE` sekarang mendapat `StateError`, padahal
dulu lolos sementara baris-baris itu hilang. Hapus dulu baris anaknya,
atau tulis test itu dengan `test` dan `migrateFresh()` (`DatabaseMigrations`
dari Laravel), yang tidak membungkus transaksi.

Rebuild hanya mengubah apa yang disebut migrasi dan membiarkan bagian lain
tabel seperti aslinya, sedangkan Laravel hanya mempertahankan kolom,
primary key, foreign key, dan kolom-kolom di dalam index:

- Index dibuat lagi dari SQL aslinya, lengkap dengan `WHERE`, ekspresi,
  `DESC`, dan `COLLATE`-nya; begitu juga trigger. View tidak berubah.
- `CHECK` (termasuk daftar nilai `enumeration`), `COLLATE`, `UNIQUE`,
  primary key gabungan, foreign key beserta aksinya, `STRICT`, dan
  `WITHOUT ROWID` tetap ada, begitu juga rowid dan penghitung
  `AUTOINCREMENT`.
- `change()` menyatakan ulang tipe, `nullable()`, default, dan
  `autoIncrement` sebuah kolom, seperti di Laravel. Primary key, `UNIQUE`,
  foreign key, collation, dan `CHECK` kolom itu tetap ada; hanya daftar
  nilai `enumeration` yang diganti. Daravel mengenali daftarnya sendiri dari tipe
  (`VARCHAR(255)`) dan bentuknya, `CHECK ("status" IN ('a', 'b'))` tanpa nama.
  Bila daftar itu hilang tanpa pengganti, `migrate` memberitahukannya. Daftar yang
  Anda tulis sendiri aman bila diberi nama:
  `CONSTRAINT known_status CHECK (...)`.
- `renameColumn` ikut mengganti nama kolom di index, trigger, view, dan
  foreign key tabel lain. Di dalam rebuild, ini butuh SQLite 3.25.
- `dropColumn` menghapus index, `UNIQUE`, dan foreign key yang memuat kolom
  itu. Bila sebuah index membaca kolom itu di `WHERE` atau di ekspresinya,
  atau sebuah trigger atau view membacanya, perubahan gagal dengan
  `StateError` yang menyebut nama objeknya dan tidak mengubah apa pun:
  hapus objek itu lebih dulu (index boleh dalam perubahan yang sama), lalu
  buat lagi sesudahnya. Kolom yang menjadi bagian primary key gabungan
  tidak bisa dihapus.

Bila rebuild gagal, misalnya karena ada baris yang ditolak tabel baru,
tabel tetap seperti semula. Virtual table tidak bisa dibangun ulang.

Di PostgreSQL, nilai-nilai sebuah `enumeration` adalah `CHECK` milik tabel.
`enumeration(...).change()` menggantinya, dan gagal dengan `23514` bila ada
baris dengan nilai yang tidak dimuat daftar baru; `change()` ke tipe lain
menghapusnya. Daravel mengenali constraint-nya dari kolomnya
(`VARCHAR(255)`), nama otomatisnya (`<tabel>_<kolom>_check`), dan isinya yang
hanya berupa daftar nilai. `renameColumn` dan `schema.rename` ikut mengganti
nama constraint itu. Constraint dengan nama lain tetap ada,
dan harus dihapus atau diubah di dalam migration. Begitu juga check pada
tabel atau kolom yang diganti namanya sebelum 1.37, karena
namanya tetap seperti saat dibuat. Daftar milik Anda pada kolom `string` yang
ditambahkan tanpa nama (`ADD CHECK (kind IN ('x', 'y'))`) tampak sama dengan
milik Daravel dan dihapus oleh `change()` pada kolom itu. Untuk
mempertahankannya, beri nama lain di migration baru yang tanggalnya sebelum
perubahan itu
(`ALTER TABLE posts RENAME CONSTRAINT posts_kind_check TO posts_kind_known`),
atau tambahkan lagi di migration baru sesudah perubahan yang sudah
dijalankan. Mengedit migration yang sudah dijalankan di production hanya
membantu database baru. Bila sebuah daftar dihapus tanpa pengganti, atau daftar
kedua pada kolom itu ikut terhapus bersama daftar yang diganti, `migrate`
mencetak constraint itu beserta statement untuk mengembalikannya.
Selengkapnya di [Upgrade](upgrading.md#postgresql).

Migrasi yang berjalan selagi aplikasi melayani request: di PostgreSQL, kolom
yang ditambahkan atau dihapus tidak mengganggu statement yang disimpan
koneksinya ([Client PostgreSQL](#client-postgresql)). Kolom yang berubah tipe
bisa menggagalkan satu transaksi di setiap isolate; tidak ada nilai yang tersimpan
salah. Bila itu tidak boleh terjadi,
tambahkan kolom dengan tipe baru, isi, biarkan aplikasi memakainya, lalu hapus
kolom lama di deploy berikutnya; atau jalankan dengan
`DB_STATEMENT_CACHE_SIZE=0` selama perubahan itu.

### Tipe yang bergantung pada database
<!-- sha256:868ae382eba6 -->

Seperti di Laravel, baris migration yang sama membuat tipe yang berbeda di
tiap database:

| Migration | PostgreSQL | MySQL | MariaDB | SQLite |
| --- | --- | --- | --- | --- |
| `table.float('ratio')` | `FLOAT(53)`: double | `FLOAT(53)`: double | `FLOAT(53)`: double | `FLOAT`: double |
| `table.float('ratio', precision: 24)` | Presisi tunggal, sekitar tujuh digit | Presisi tunggal | Presisi tunggal | `FLOAT`: double |
| `table.uuid('id')`, `foreignUuid`, `uuidMorphs` | `UUID` | `CHAR(36)` | `UUID` sejak 10.7 dengan driver `mariadb`, selain itu `CHAR(36)` | `VARCHAR(36)` |
| `table.date('day').useCurrent()` | `DEFAULT CURRENT_DATE` | `DEFAULT (CURDATE())`, sejak 8.0.13 | `DEFAULT (CURDATE())` | `DEFAULT CURRENT_DATE` |

Kolom `UUID` menolak teks yang bukan UUID, dan mengembalikan UUID yang ditulis
dengan huruf besar dalam huruf kecil. Di MariaDB kolom ini tidak bisa menjadi
foreign key ke id `CHAR(36)`: untuk tabel yang dibuat dengan driver `mysql`,
atau sebelum Daravel 1.35, tulis kolomnya sama seperti id itu:

```dart
await schema.create('orders', (table) {
  table.id();
  table.char('user_id', length: 36);
  table.foreign(['user_id']).references('id').on('users');
});
```

### Modifier kolom yang bergantung pada database
<!-- sha256:599b72cc63c3 -->

Seperti di Laravel, database yang tidak punya sebuah modifier
mengabaikannya tanpa pesan:

| Migration | MySQL, MariaDB | PostgreSQL | SQLite |
| --- | --- | --- | --- |
| `table.timestamp('seen_at').useCurrentOnUpdate()` | `ON UPDATE CURRENT_TIMESTAMP` | Diabaikan | Diabaikan |
| `table.string('code').charset('latin1')` | `CHARACTER SET latin1` | Diabaikan | Diabaikan |
| `table.string('code').collation('utf8mb4_bin')` | `COLLATE utf8mb4_bin` | `COLLATE "..."`, dengan collation miliknya sendiri: `C`, `en-x-icu` | `COLLATE "..."`: `NOCASE`, `RTRIM` |
| `table.charset('latin1')`, `table.collation('latin1_bin')`, milik tabel di `create` | `DEFAULT CHARACTER SET latin1 COLLATE latin1_bin` | Diabaikan | Diabaikan |

`useCurrentOnUpdate()` membuat server mengisi kolom `timestamp` atau
`dateTime` dengan waktu sekarang saat sebuah update mengubah barisnya dan
tidak memberi nilai untuk kolom itu, dengan presisi kolomnya
(`timestamp('seen_at', precision: 3)` menghasilkan
`ON UPDATE CURRENT_TIMESTAMP(3)`). Modifier ini bisa dipakai bersama
`useCurrent()`, bersama default lain, atau tanpa default. Kolom bertipe lain
mengabaikannya. Di PostgreSQL dan SQLite kolom itu tetap berisi waktu yang
lama: isi dari aplikasi, seperti yang dilakukan model pada `updated_at`.

`change()` menyatakan ulang seluruh kolom di MySQL dan MariaDB. Kolom yang
diubah tanpa `useCurrentOnUpdate()` kehilangan modifier itu, seperti di
Laravel.

Setiap database punya collation dengan namanya sendiri, jadi migration yang
berjalan di lebih dari satu database memeriksa `schema.grammar.dialect` untuk
memilih namanya. Tabel tanpa `charset()` dan `collation()` memakai `utf8mb4` dengan
`utf8mb4_unicode_ci` di MySQL dan MariaDB. Bila hanya salah satunya yang
disebut, server menambahkan pasangannya yang cocok, sedangkan Laravel
menambahkan milik koneksinya, yang bisa ditolak server. Nama hanya boleh
berisi huruf, angka, dan `_`, dan di PostgreSQL juga `.`, `-`, `@`, dan
spasi; selain itu `ArgumentError` sebelum apa pun dijalankan, di database yang
memakai nama itu: yang mengabaikannya tidak memeriksanya.

`change()` yang tidak menyebutnya lagi memberi kolom itu character set dan
collation milik tabel di MySQL dan MariaDB, dan collation default di
PostgreSQL, seperti di Laravel. Di SQLite kolom itu mempertahankan
collation-nya, sedangkan Laravel menghapusnya: sebut `BINARY`, default di
sana, untuk melepasnya.

### Kolom generated
<!-- sha256:f27003ab84fe -->

`virtualAs` dan `storedAs` menjadikan kolom generated, seperti di Laravel:
database menghitungnya dari sebuah ekspresi, dan menolak nilai untuknya.

```dart
await schema.table('conversations', (table) {
  table
      .tinyInteger('active_flag')
      .nullable()
      .virtualAs("CASE WHEN status IN ('open', 'pending') THEN 1 END");
  table.unique(['tenant_id', 'contact_id', 'active_flag']);
});
```

| Database | `virtualAs` | `storedAs` |
| --- | --- | --- |
| MySQL, MariaDB | `GENERATED ALWAYS AS (...) VIRTUAL` | `GENERATED ALWAYS AS (...) STORED` |
| PostgreSQL | Ditolak dengan `UnsupportedError`, karena Laravel tidak punya kolom virtual di sana (PostgreSQL baru punya sejak versi 18) | `GENERATED ALWAYS AS (...) STORED` |
| SQLite | `GENERATED ALWAYS AS (...) VIRTUAL` | `GENERATED ALWAYS AS (...) STORED` |

- Ekspresinya adalah SQL yang ditulis apa adanya ke dalam statement.
  Tulis dengan SQL yang dibaca setiap database tempat migrasi berjalan
  (`char_length` di MySQL adalah `length` di SQLite), dan jangan pernah
  menyusunnya dari input.
- Kolom generated tidak menerima default: `defaultTo`, `defaultRaw`, dan
  `useCurrent` padanya memberi `ArgumentError`. Begitu juga key
  auto-increment: `id().storedAs(...)`.
- MariaDB menolak `NULL` dan `NOT NULL` pada kolom generated. Di MySQL dan
  MariaDB, kolom yang nullable tidak mendapat klausa null, seperti yang
  ditulis Laravel. Kolom yang tidak nullable menjadi `NOT NULL` di MySQL,
  dan ditolak Daravel di MariaDB dengan `UnsupportedError`: beri
  `nullable()`.
- Di `Schema.table`, SQLite menambah kolom virtual dengan `ALTER TABLE`
  dan membangun ulang tabel untuk kolom stored, yang tidak bisa ditambah
  `ALTER TABLE` ke tabel yang sudah berisi baris. Dengan `change()`, MySQL
  dan MariaDB menulis `MODIFY`, SQLite membangun ulang tabel dan
  menghitung kolomnya lagi, dan PostgreSQL menolaknya dengan
  `UnsupportedError`: hapus kolomnya lalu tambahkan lagi.
- `ModelDefinition(generated: [...])` menyebut kolom generated sebuah
  model: save tidak menyertakannya di insert dan update, dan mass
  assignment mengabaikannya, sehingga `create(other.toMap())` berhasil.
  Model tetap membacanya. `dartisan model:sync` menulis daftar kolom itu
  dari tabel ke model sebagai `generatedColumns`, dan memberi peringatan
  selama definisinya belum memberi `generated: User.generatedColumns`.
  Ia juga memberi kolom generated getter saja dan tidak menyertakannya di
  `createWith` dan `fillWith`. Lihat
  [Kolom generated](orm.md#kolom-generated). Tanpa daftar itu, map yang
  membawa kolom generated tetap menulisnya, dan database menolak
  penulisan itu (MariaDB tanpa `sql_mode` strict mengabaikannya dengan
  warning).
- `dartisan db:table` menyebut kolom generated di kolom `Key`-nya
  (`virtual generated` atau `stored generated`).

### Default berupa ekspresi
<!-- sha256:71b53bcc606a -->

`defaultTo(value)` menulis nilai sebagai literal SQL. `defaultRaw(expression)`,
yaitu `->default(DB::raw(...))` dari Laravel, menulis SQL apa adanya: jangan
pernah menyusunnya dari input. Sebuah ekspresi jarang ditulis sama di setiap
database, jadi `defaultRaw` juga menerima satu ekspresi per database.
`sqlite:`, `postgres:`, `mysql:` (MySQL, dan MariaDB kecuali `mariadb:`
diberikan) dan `mariadb:` menggantikan argumen pertama di database
masing-masing:

```dart
table.integer('ts_created_at').nullable().defaultRaw(
  'unix_timestamp()',
  sqlite: "CAST(strftime('%s', 'now') AS INTEGER)",
  postgres: 'extract(epoch from now())::integer',
);
```

Dengan cara ini migrasi mereproduksi default yang sudah dimiliki tabel milik
Laravel. Di sini default itu adalah `DEFAULT unix_timestamp()` di MariaDB,
dan database SQLite untuk test tetap bisa dibangun. Tanpa default itu,
database yang dibangun Daravel mengisi kolom dengan `NULL`, padahal database
milik Laravel mengisinya dengan waktu saat itu, sehingga baris yang
dimasukkan Daravel berbeda.

SQLite dan MySQL (sejak 8.0.13) hanya menerima default berupa ekspresi di
dalam tanda kurung, jadi Daravel menambahkannya di kedua database itu bila
ekspresinya memerlukannya. Hasilnya `DEFAULT (unix_timestamp())` di MySQL dan
`DEFAULT (CAST(...))` di SQLite. Literal (`0`, `'draft'`, `NULL`) dan
ekspresi yang sudah di dalam tanda kurung ditulis apa adanya. Begitu pula,
di SQLite, kata tunggal seperti `CURRENT_DATE` dan string berpetik ganda
(`"abc"`) yang dibaca kembali dari skema lama. Di MySQL, kata tunggal yang
ditulis apa adanya hanya `NULL`, `TRUE`, `FALSE`, dan waktu saat ini,
dengan presisi dan `ON UPDATE` (`CURRENT_TIMESTAMP(6) ON UPDATE
CURRENT_TIMESTAMP(6)`, `NOW()`, `LOCALTIME`). `CURRENT_DATE` dan
`CURRENT_TIME` diberi tanda kurung di sana, sesuai syarat MySQL. PostgreSQL dan MariaDB menerima setiap
ekspresi apa adanya. Tabel SQLite yang dibangun ulang untuk sebuah
perubahan juga tetap menulis default berupa ekspresi di dalam tanda kurung.
`PRAGMA table_info` melaporkan default itu tanpa tanda kurung, dan sebelum
rilis ini tabel hasil rebuild gagal dibuat.

Untuk memeriksa apakah migrasi cocok dengan database yang sedang dipakai,
jalankan `dartisan schema:diff` ([Membandingkan migrasi dengan
database](#membandingkan-migrasi-dengan-database)). Command itu
membandingkan apa yang dilaporkan `Schema.getColumns` (di bawah).
`defaultValue` adalah default seperti yang ditulis kembali oleh setiap
database, misalnya `unix_timestamp()` di MariaDB,
`extract(epoch from now())::integer` di PostgreSQL, dan ekspresinya tanpa
tanda kurung terluar di SQLite. `defaultIsExpression` membedakan ekspresi
seperti itu dari default literal.

### Membaca skema
<!-- sha256:1a77b21ed946 -->

`Schema.hasTable`, `Schema.hasColumn`, dan `Schema.getColumns` (serta
`hasColumns` pada `SchemaBuilder`) membaca tabel seperti yang dilaporkan
database. `getColumns` memberi satu `ColumnInfo` per kolom: `name`,
`type`, `nullable`, `defaultValue`, `defaultIsExpression`,
`autoIncrement`, `primary`, `generation`, dan `onUpdate`.

`defaultIsExpression` bernilai true untuk default yang dihitung database
untuk setiap baris (`unix_timestamp()`, `CURRENT_TIMESTAMP`,
`nextval(...)`), seperti yang ditulis `defaultRaw`. Nilainya false untuk
literal (`'draft'`, `0`, `NULL`), seperti yang ditulis `defaultTo`, dan
untuk kolom tanpa default. MySQL menandai ekspresi dengan
`DEFAULT_GENERATED` di `information_schema.columns`. MariaDB, PostgreSQL,
dan SQLite memberi tanda kutip pada string literal, sedangkan ekspresi
tetap tanpa tanda kutip. Koneksi `mysql` ke server MariaDB membacanya
seperti MariaDB.

`generation` adalah key `generation` dari
`Schema::getColumns()` Laravel. Untuk kolom generated, isinya
`ColumnGeneration` dengan `type`-nya (`ColumnGenerationType.virtual` atau
`ColumnGenerationType.stored`) dan `expression`-nya seperti yang ditulis
database. Untuk kolom lain, isinya null.

`onUpdate` adalah nilai yang diisikan MySQL atau MariaDB ke kolom itu saat
sebuah update mengubah barisnya dan tidak memberi nilai untuknya:
`CURRENT_TIMESTAMP`, atau `CURRENT_TIMESTAMP(6)` dengan presisi, dengan
ejaan yang sama di keduanya. Untuk kolom lain, dan di PostgreSQL dan SQLite,
isinya null.

| Database | Asal generation |
| --- | --- |
| MySQL, MariaDB | `information_schema.columns`: `GENERATION_EXPRESSION`, dan `EXTRA` untuk virtual atau stored. MySQL menulis ekspresinya dengan backtick (``lower(`a`)``), dan MariaDB menulis `lower()` sebagai `lcase()`. `EXTRA` yang tidak menyebut `VIRTUAL GENERATED` maupun `STORED GENERATED` menghasilkan virtual; Laravel memberi `type` null di situ. |
| PostgreSQL | `information_schema.columns` (`is_generated`, `generation_expression`), dan `pg_attribute.attgenerated` untuk virtual atau stored. Kolom generated virtual ada sejak PostgreSQL 18. |
| SQLite | `PRAGMA table_xinfo` (`hidden` 2 berarti virtual, 3 berarti stored), dan ekspresinya dari statement `CREATE TABLE` tabel itu, seperti yang dibaca Laravel. |

Di SQLite, pemanggilan ini mencantumkan kolom generated sejak 1.29.0.
Sebelumnya, pemanggilan ini membaca `PRAGMA table_info`, yang tidak
mencantumkan kolom generated, sehingga `hasColumn` menjawab false untuk
kolom seperti itu. Kolom tersembunyi milik virtual table, seperti `rank`
pada tabel fts5, tetap tidak dicantumkan. Laravel mencantumkannya.
Library SQLite yang lebih tua dari 3.26 tidak punya `table_xinfo`; di
sana Daravel membaca `table_info`, dan tidak ada kolom generated yang
terlewat, karena SQLite baru punya kolom generated sejak 3.31. Daravel
tidak menyebut versi minimum SQLite.

Saat Daravel membangun ulang tabel SQLite untuk suatu perubahan, kolom
generated mempertahankan definisinya, dan SQLite menghitungnya lagi di
tabel baru. Baris disalin tanpa kolom itu. Kolom yang di-rename dalam
perubahan yang sama ikut di-rename di dalam ekspresi, seperti yang
dilakukan `ALTER TABLE ... RENAME COLUMN`. Menghapus kolom yang dipakai
sebuah ekspresi gagal, seperti `ALTER TABLE ... DROP COLUMN`: hapus kolom
generated-nya dalam perubahan yang sama, atau lebih dulu. Kolom generated
yang diubah dengan `change()` tanpa `virtualAs` atau `storedAs` menjadi
kolom biasa dan mempertahankan nilainya. Bila Daravel tidak bisa membaca
ekspresi sebuah kolom generated dari statement `CREATE TABLE`, rebuild
melempar `StateError` sebelum menulis apa pun, karena tabel hasil rebuild
akan kehilangan kolom itu.

## Model
<!-- sha256:1737da74aae6 -->

Model adalah "hybrid active record": wadah atribut ditambah
`ModelDefinition` statis yang menggantikan property ajaib dari Laravel.

<!-- include: packages/daravel/test/docs/guide_examples_test.dart#model -->
```dart
final class Post extends Model {
  static final ModelDefinition<Post> definition = ModelDefinition<Post>(
    table: 'posts',
    factory: Post.new,
    fillable: ['title', 'body', 'published'],
    casts: {'published': Cast.boolean},
    attributes: {'published': false},
    scopes: {
      'published': (query, args) => query.where(Post.cols.published.eq(true)),
    },
  );

  @override
  ModelDefinition<Post> get modelDefinition => Post.definition;

  // <dartisan:statics>
  static ModelQuery<Post> query() => definition.query();
  static Future<Post?> find(Object id) => query().find(id);
  static Future<Post> findOrFail(Object id) => query().findOrFail(id);
  static Future<Post> create(Map<String, Object?> attributes) =>
      query().create(attributes);
  static Future<ModelCollection<Post>> all() => query().get();
  static ModelQuery<Post> where(
    Object column, [
    Object? operatorOrValue = QueryBuilder.absent,
    Object? value = QueryBuilder.absent,
  ]) => query().where(column, operatorOrValue, value);
  // </dartisan:statics>

  // <dartisan:accessors>
  /// The columns of `posts`, for typed queries: `Post.cols.id`.
  static const cols = (
    id: ModelColumn<Post, int>('id'),
    title: ModelColumn<Post, String>('title'),
    body: ModelColumn<Post, String?>('body'),
    published: ModelColumn<Post, bool>('published'),
  );
  int get id => getAttr('id');
  String get title => getAttr('title');
  bool get published => getAttr('published');
  // </dartisan:accessors>
}
```
<!-- /include -->

`attributes:` adalah `$attributes` dari Laravel: post baru dimulai dalam
keadaan belum terbit, karena nilai bawaan database tidak dibaca kembali
setelah insert (lihat [Atribut](orm.md#atribut)). `dartisan make:model`
menulis class beserta blok `<dartisan:statics>`-nya (`Post.findOrFail`,
`Post.create`, ...), dan `dartisan model:sync` menulis anggota bertipe dari
tabel: record `cols` berisi kolom bertipe
(`where(Post.cols.published.eq(true))` adalah `where('published', true)`
dengan nama kolom dan tipe nilainya diperiksa compiler), getter, setter, dan
`createWith`, di antara penanda `<dartisan:accessors>`. Contoh di atas
menampilkan sebagian region itu: `cols` tanpa kolom timestamp, dan tiga di
antara getter-nya. Relasi (`HasOne`,
`HasMany`, `BelongsTo`, `BelongsToMany`, `HasManyThrough`, dan
[relasi polimorfik](orm.md#relasi-polimorfik)) dideklarasikan di
`relations:` dan di-eager load dengan `with_([...])` (`with` adalah kata
yang dicadangkan di Dart). Soft delete, observer, event model, global scope,
`withCount`, dan `whereHas` (bersarang) bekerja seperti di Eloquent.

`ModelDefinition.morphClass` adalah nama kelas Laravel dari model
(`App\Models\Post` secara default). Nilai ini disimpan di kolom polimorfik
seperti `personal_access_tokens.tokenable_type`, kecuali `Relation.morphMap`
memberi model itu alias, dan dipakai di
`No query results for model [App\Models\Post] 1`.

### Menyinkronkan model
<!-- sha256:b21d4e359f08 -->

`dartisan model:sync` menulis ulang region bangkitan setiap model dari
tabelnya. Perintah ini tidak mengompilasi aplikasi: ia membaca model dari
kode sumbernya dan tabel lewat koneksi yang dikonfigurasi environment
(`.env`, `DB_*`), dengan driver dari `bootstrap/database.dart`
(`databaseDrivers`; proyek baru sudah memilikinya). Jadi kode bangkitan
yang tidak lagi diterima aplikasi, misalnya accessor yang tipenya berubah,
diperbaiki dengan sync ulang.

- `--check` tidak menulis apa pun dan keluar dengan kode 1 bila ada model
  yang usang (CI).
- Model yang tabelnya belum ada tidak bisa disinkronkan: perintah ini
  menyebutkannya, tetap menulis model lain, lalu keluar dengan kode 1. Jadi
  jalankan `dartisan migrate` dulu, juga di CI. Yang dibaca adalah koneksi
  default; model dengan `connection:` sendiri dilewati bila tabelnya tidak
  ada di sana, dan itu bukan kegagalan.
- Kolom generated (`ColumnInfo.generation`) mendapat getter dan entri
  `cols`, tetapi tidak mendapat setter maupun parameter `createWith`,
  `makeWith`, `fillWith`, atau `updateWith`: database yang menghitungnya
  dan menolak nilai untuknya. Kolom generated yang `NOT NULL` juga
  mendapat peringatan: model yang dibuat dengan `create()` atau
  `createWith()` tidak melihat nilainya, sehingga getter-nya melempar
  error sampai `refresh()`.
- `--boot` membaca skema lewat aplikasi (yang harus bisa dikompilasi),
  untuk koneksi yang dikonfigurasi aplikasi di dalam kode.
- `--reset-regions` mengosongkan region bangkitan `accessors` dan
  `relation-path` (tidak pernah `statics`), dengan `--dry-run` untuk
  melihat dulu mana saja.
- Proyek tanpa `bootstrap/database.dart` tetap bisa sync: `sqlite` dan
  `pgsql` sudah bawaan, dan `daravel_mysql` dipakai bila `pubspec.yaml`
  bergantung padanya.

Tanpa `dartisan` global, `dart run dartisan_cli:dartisan model:sync`
melakukan hal yang sama dari direktori proyek; `dart run bin/dartisan.dart
model:sync` mengompilasi aplikasi lebih dulu.

### ID bertipe (opt-in)
<!-- sha256:f299f719ed3a -->

Opsi khusus Daravel: dengan `dartisan model:sync --typed-ids`, sebuah
model mendapat [extension type](https://dart.dev/language/extension-types)
untuk primary key-nya, sehingga ID salah tipe tertangkap saat kompilasi:
`Post.find(user.id)` tidak lagi bisa dikompilasi begitu `find` menerima
`PostId`. Model cukup sekali ikut serta dan tetap ikut serta. Flag ini
menulis ID di region `// <dartisan:ids>` di file model, dan `model:sync`
berikutnya mempertahankannya tanpa flag. Karena itu Anda bisa mencobanya
pada beberapa model dulu:

```bash
dart run bin/dartisan.dart model:sync --typed-ids                     # semua model
dart run bin/dartisan.dart model:sync Attempt AttemptItem --typed-ids  # dua model ini
dart run bin/dartisan.dart model:sync                                 # keduanya tetap
```

Region itu ada di akhir file model (dari stub `model.id`, lihat
`stub:publish`). Flag ini juga memberi tipe pada getter primary key dan
mengganti tipe `find` dan `findOrFail` hasil generator di region
`<dartisan:statics>`. Statics yang Anda tulis sendiri tetap dengan tipenya.
Key yang bukan integer maupun teks mendapat peringatan dan tidak mendapat
ID bertipe.

Foreign key mendapat ID bertipe dari model yang dirujuknya, dibaca dari
constraint foreign key tabel (`Schema.getForeignKeys`). Bila
`assessment_id` di-constrain ke `assessments`,
`Assessment.find(session.assessmentId)` bisa dikompilasi tanpa cast,
sedangkan `Assessment.find(session.userId)` tidak. Ini berlaku untuk
getter, setter, `cols` (`Session.cols.assessmentId.eq(...)` menerima
`AssessmentId`), `createWith`, dan `updateWith`. Bila modelnya ada di file
lain, `model:sync` menambahkan satu import file itu bila belum ada yang
membawa tipenya ke file tersebut (import model itu, atau `models.dart`).
Import yang ditambahkan dicetak, dan import Anda tidak pernah dihapus atau
diurutkan ulang. Foreign key tetap `int` bila:
- model yang dirujuk tidak punya ID bertipe (`model:sync` menyebutnya);
- tidak ada model di `lib/app/models` untuk tabel yang dirujuk (satu
  baris ringkasan), atau ada dua model untuk tabel itu (peringatan);
- key-nya komposit, atau merujuk kolom selain primary key;
- model meng-cast kolom itu sendiri (`casts:` yang menang);
- driver database tidak melaporkan foreign key.

Key polimorfik (`commentable_id` dengan `commentable_type`) tidak punya
constraint, sehingga tetap tidak bertipe.

Untuk mengeluarkan model dari opt-in, hapus region `<dartisan:ids>`-nya
dan `idType:` yang Anda berikan ke `ModelDefinition`-nya, lalu jalankan
`model:sync`: key-nya, `find`/`findOrFail`-nya, dan foreign key yang
merujuknya kembali menjadi `int`/`Object`.

```dart
// <dartisan:statics>
static Future<Post?> find(PostId id) => query().find(id);
static Future<Post> findOrFail(PostId id) => query().findOrFail(id);
// </dartisan:statics>

// <dartisan:accessors>
PostId get id => getAttr('id');
// </dartisan:accessors>

// <dartisan:ids>
extension type const PostId(int value) implements int {
  static PostId parse(String raw) => PostId(int.parse(raw));
}
// </dartisan:ids>
```

Extension type dihapus saat runtime: `PostId` adalah `int` di JSON, di
binding SQL, dan di tabel yang dipakai bersama Laravel, tanpa biaya
tambahan. Karena `PostId` meng-implement `int`, `int n = post.id` tetap
bisa dikompilasi; arah sebaliknya butuh `PostId(5)`, juga untuk literal.
`TypedId<Post>` adalah varian generik untuk kode yang bekerja lintas model.

Parameter route membaca ID bertipe dengan `request.param<PostId>('post')`,
yang mem-parse nilainya sebagai representasinya (`int`) dan menjawab 404
untuk sebuah kata. Untuk pengecekan yang lebih ketat, berikan parser, atau
daftarkan satu parser per nama parameter di `bootstrap/ids.dart`:

```dart
// bootstrap/ids.dart
void registerIds(IdParsers ids) {
  ids.register<PostId>('post', PostId.parse);
}

// bootstrap/app.dart
.withIds(registerIds)

// sebuah handler
final post = await Post.findOrFail(request.param<PostId>('post'));
final same = request.param<PostId>('post', parse: PostId.parse);
```

Registry ini memakai nama parameter sebagai key karena extension type
dihapus saat runtime: `PostId` dan `UserId` sama-sama `int`, sehingga
`param<PostId>` tidak bisa memilih parser dari tipenya. `FormatException`
atau `ArgumentError` dari parser menjawab 404. Route model binding
(`router.bindModel`) mem-parse lewat `ModelDefinition(idType: ...)` bila
Anda mengisinya, misalnya `idType: IdType.integer(PostId.new)` atau
`IdType.string(...)` untuk UUID dan ULID. ID bertipe hanya mengecek tipe:
input yang masuk ke SQL tetap dijaga oleh binding dan lint
`no_sql_string_interpolation`.

## Query
<!-- sha256:d6ca008f759c -->

<!-- include: packages/daravel/test/docs/guide_examples_test.dart#query -->
```dart
await Post.create({'title': 'Hello', 'published': true});
await DB.table('posts').insert({'title': 'Draft'});

final published = await Post.where(Post.cols.published.eq(true))
    .orderByDesc(Post.cols.id)
    .get();
final titles = await DB.table('posts').orderBy('id').pluck('title');
final count = await Post.query().scope('published').count();

await DB.transaction(() async {
  final post = await Post.findOrFail(1);
  await post.update({'title': 'Hello, Daravel'});
});
```
<!-- /include -->

Query berjalan sebagaimana adanya saat Anda memanggilnya, dan subquery dihitung
sebagaimana adanya saat Anda memberikannya ke query lain: apa yang ditambahkan ke
kedua builder itu sesudahnya hanya berlaku untuk pemakaian berikutnya.

Subquery adalah `QueryBuilder` atau query sebuah model, seperti di Laravel:
`whereIn`, `whereExists` dan kerabatnya, `selectSub`, `fromSub`, `joinSub`,
`union`, dan nilai pada `where` menerima keduanya. Query model tetap membawa
global scope-nya di sana, sehingga baris yang di-soft delete tidak ada di
subquery kecuali diminta dengan `withTrashed()`:

```dart
final posts = await Post.query()
    .whereIn('user_id', User.query().where('active', true).select(['id']))
    .get();
```

Seluruh query berjalan di satu koneksi. Karena itu subquery dari koneksi ke
database lain ditolak dengan `ArgumentError`, juga yang dibuat `whereHas` dan
`withCount` untuk model yang punya `connection` sendiri: tabel bernama sama akan
dibaca di database yang salah. Ambil dulu nilainya
(`final ids = await reports.pluck('id')`), lalu berikan ke `whereIn`.

- Dua koneksi ke satu database (server yang sama, user lain) boleh.
- Di MySQL dan MariaDB, database lain di server yang sama boleh asalkan setiap
  tabel di subquery ditulis dengan nama database-nya (`reporting.reports`). Di
  PostgreSQL, `search_path` lain boleh asalkan setiap tabel ditulis dengan nama
  schema-nya (koneksi tanpa `search_path` dihitung `public`).
- Dua nama untuk satu server dihitung dua, juga nama primary dan replikanya:
  tulis subquery-nya di koneksi query itu.

Laravel menulis sendiri nama database yang lain di depan tabel pertama, dan
tidak memeriksa apakah database itu ada di server yang sama.

`pluck()` pada query sebuah model memberikan nilai seperti yang tersimpan di
database, sedangkan Laravel menerapkan cast modelnya.
`(await Post.query().get()).pluck('meta')` memberikan nilai yang sudah di-cast.

MySQL dan MariaDB membandingkan kolom teks dengan angka sebagai angka:
`where('code', 5)` juga menemukan `'05'` dan `'5 boxes'`, dan membaca semua
baris karena tidak ada index yang terpakai. Tulis `where('code', '5')`.
PostgreSQL dan SQLite membandingkan teksnya.

Transaksi mengikuti zone: pemanggilan bersarang menjadi savepoint, dan
callback after-commit (`DB.afterCommit(callback)`, yang dipakai job di queue
dan `Event.dispatchAfterCommit`) hanya berjalan saat transaksi terluar
di-commit, dan langsung berjalan di luar transaksi. `DB.afterRollback(callback)`
adalah kebalikannya: membatalkan pekerjaan di luar database saat level-nya
di-rollback. Keduanya mengikuti transaksi tempat mereka dipanggil, di koneksi
mana pun (`DB.transaction(..., connection: 'legacy')`). Di transaksi yang
berada di dalam transaksi koneksi lain, yang diikuti adalah transaksi yang
paling dalam, seperti di Laravel. Pekerjaan itu lalu berjalan di dalam
transaksi luar: dengan queue `database` di koneksi transaksi luar, worker baru
melihat job setelah transaksi luar di-commit, dan rollback transaksi luar
membuang job itu lagi, walaupun transaksi dalam sudah di-commit. Lock milik
unique job ikut dilepas. Jika saat itu transaksi luar sudah berakhir karena
`timeout:`-nya terlampaui, pekerjaan berjalan di luar transaksi tersebut dan job
tetap masuk queue. Jika sebuah savepoint di transaksi luar gagal di-rollback
(deadlock di MySQL, disk penuh di SQLite), transaksi luar hanya bisa di-rollback,
tetapi body-nya masih berjalan: pekerjaan itu baru dijalankan setelah transaksi
luar berakhir.

`DB.transactionLevel()` menyebutkan berapa level yang sedang terbuka
(`DB::transactionLevel()` dari Laravel: 0 di luar, 1 di dalam transaksi,
bertambah satu untuk setiap savepoint). Seperti di Laravel, transaksi
tempat `refreshDatabase` menjalankan setiap test ikut dihitung, begitu pula
oleh `DB.inTransaction`. `DB.applicationTransactionLevel()` dan
`DB.inApplicationTransaction` tidak menghitung transaksi itu: 0 dan false
di dalam body test, sama seperti di production. Kode yang harus memiliki
transaksinya sendiri, dan tidak boleh menjadi savepoint dari transaksi
pemanggilnya (tempat `attempts:` tidak mengulang), bisa memeriksanya dan
diuji dari kedua sisi:

```dart
if (DB.inApplicationTransaction) {
  throw StateError('reserve must not run inside a transaction');
}
```

Dart bisa menjalankan beberapa hal sekaligus di dalam satu transaksi, hal
yang tidak bisa dilakukan PHP, jadi tiga aturan menjaganya tetap aman:

- Transaksi bersarang yang dimulai bersamaan (`Future.wait([DB.transaction(...),
  DB.transaction(...)])`) berjalan satu per satu, karena savepoint di sebuah
  koneksi membentuk stack. Biasanya, jika callback gagal, hanya pekerjaannya
  sendiri yang di-rollback. Jika rollback ke savepoint gagal atau PostgreSQL
  menolak pembuatan savepoint, level yang membungkusnya juga gagal.
  Sekalipun Anda menangkap error lalu kembali secara normal, level itu
  mencoba melakukan rollback, menjalankan callback rollback, melewati
  `afterCommit`, dan melempar `StateError`.
- Query yang berjalan setelah transaksinya selesai (`await` yang
  terlupakan) melempar `StateError` alih-alih berjalan di luar transaksi.
  `await` setiap query di dalam `DB.transaction`; `dartisan lint`
  (`unawaited_in_db_transaction`) menunjukkan yang tidak, termasuk
  `unawaited(...)` dan `.ignore()`.
  Query yang sudah dimulai body tetapi belum di-`await` saat body selesai
  tetap bagian dari transaksinya, bersama query yang langsung menyusul
  darinya: transaksi itu, bersarang atau tidak, menunggunya dan menyimpan
  semuanya. Jika salah satunya gagal setelah body selesai, level itu
  di-rollback dan `DB.transaction` melempar error query tersebut. Error yang
  sudah di-`await` dan ditangkap body tidak dihitung, begitu pula error yang
  datang selagi body masih berjalan. Query baru yang masih datang setelah
  sepuluh detik ditolak, dan level itu di-rollback.
  `DB.transaction` bersarang yang masih terbuka saat body di sekitarnya
  selesai ikut membatalkan body itu: `DB.transaction` melempar `StateError`
  yang menyebut savepoint yang masih terbuka, menjalankan callback rollback,
  dan tidak mengirim job apa pun, karena pekerjaan bersarangnya belum punya
  hasil akhir.
- Callback milik transaksi bersarang (`DB.afterRollback`, dan `afterCommit`
  dalam test dengan `refreshDatabase`) berjalan sebelum transaksi bersarang
  berikutnya di level yang sama dimulai. Karena itu, di dalam callback
  jangan menunggu transaksi berikutnya itu, atau query yang dipanggil
  setelahnya: keduanya akan saling menunggu, sampai `timeout:` transaksi di
  sekitarnya atau selamanya. Kerjakan hal seperti itu setelah keduanya
  selesai. Query lain di level itu tidak menunggu callback, hanya transaksi
  yang sedang dibuka callback itu. `await` transaksi yang dimulai di dalam
  callback, dan jangan menunggu pekerjaan transaksi di sekitarnya dari dalam
  transaksi itu: bila sepuluh detik tidak menjalankan query sementara
  pekerjaan di luar callback menunggunya, transaksi itu di-rollback dengan
  `StateError`.

Transaksi menahan koneksinya sampai selesai, sehingga body yang menunggu
panggilan eksternal yang lambat bisa menghabiskan pool.
`DB.transaction(fn, timeout: 10.seconds)` menghentikan body yang
masih berjalan setelah waktu itu: pekerjaannya di-rollback, koneksinya
kembali ke pool, dan pemanggilannya melempar `TransactionTimeoutException`
(tidak pernah di-retry), begitu juga query berikutnya dari body tersebut,
termasuk `DB.transaction` bersarang (savepoint-nya berakhir bersama level
yang timeout, sehingga tidak pernah menulis ke transaksi di sekitarnya atau
di luar transaksi). Query yang sudah menunggu di dalam database (misalnya pada row lock) baru
selesai saat database melepaskannya, jadi pasangkan dengan lock timeout
dari database itu sendiri. Body yang membuat isolate sibuk melewati waktu itu
di-rollback saat selesai. SQLite menjalankan satu transaksi pada satu waktu di
koneksinya: di sana timeout itu, dan pembatalan request atau job, juga
mengakhiri penantian terhadap transaksi yang lebih dulu.

Query builder bersifat mutable, seperti di Laravel: setiap pemanggilan
`where…` atau `orderBy…` pada `DB.table(...)`, `Model.query()`, atau
`Model.where(...)` mengubah builder itu dan mengembalikan builder yang sama,
sehingga pemanggilan yang hasilnya dibuang tetap berlaku. Untuk
mencabangkan satu query dasar menjadi dua, panggil `clone()` pada builder
`DB.table(...)` terlebih dahulu. Query model tidak punya `clone()`; mulai
setiap cabang dari `Model.query()` masing-masing.

<!-- include: packages/daravel/test/docs/database_examples_test.dart#mutable-builder -->
```dart
final query = DB.table('posts').where('user_id', 1);
query.whereNotIn('title', ['Hello']); // result unused, still applies
final drafts = await query.pluck('title'); // ['Ana draft']

// clone() branches one base query without changing it.
final base = DB.table('posts').where('user_id', 1).orderBy('id');
final hello = await base.clone().where('title', 'Hello').pluck('title');
final all = await base.pluck('title'); // ['Hello', 'Ana draft']
```
<!-- /include -->

### Kondisi bersarang
<!-- sha256:5b5b94a1edbb -->

`whereNested(callback)` menaruh kondisi di dalam tanda kurung, seperti
`whereNested` di Laravel; `whereNested(callback, 'or')` menggabungkan grup
itu dengan `OR`. Grup tanpa kondisi tidak menambahkan apa pun.
`where(closure)` dan `orWhere(closure)` membangun grup yang sama, seperti
di Laravel.

<!-- include: packages/daravel/test/docs/database_examples_test.dart#nested-where -->
```dart
// WHERE published = ? AND (user_id = ? OR title = ?)
final drafts = await Post.query()
    .where(Post.cols.published.eq(false))
    .whereNested((q) => q.where('user_id', 2).orWhere('title', 'Hello'))
    .get();
// The same group through where: its closure needs the parameter type.
final same = await Post.query()
    .where(Post.cols.published.eq(false))
    .where(
      (QueryBuilder q) => q.where('user_id', 2).orWhere('title', 'Hello'),
    )
    .get();

// value<T> takes T from a declared type or a type argument.
final String? title = await DB.table('posts').where('id', 1).value('title');
final other = await DB.table('posts').where('id', 2).value<String>('title');
```
<!-- /include -->

Dengan `strict-inference` (aktif di `analysis_options.yaml` yang ditulis
`dartisan new`), dua pemanggilan butuh tipe yang bisa dilihat analyzer:

- `where((q) => ...)` dilaporkan sebagai
  `inference_failure_on_untyped_parameter`: `where` menerima argumen
  pertamanya sebagai `Object`, sehingga parameter closure tidak punya
  sumber tipe. Tulis `whereNested((q) => ...)`, atau
  `where((QueryBuilder q) => ...)`.
- `final title = await query.value('title');` dilaporkan sebagai
  `inference_failure_on_function_invocation`: tidak ada yang memberi `T`
  pada `value<T>`. Deklarasikan tipe variabelnya
  (`final String? title = await query.value('title');`) atau berikan
  (`query.value<String>('title')`).

Closure yang membangun query tidak boleh `async`: ia langsung dijalankan dan
tidak ada yang menunggunya, sehingga kondisi yang ditambahkan setelah `await`
pertamanya akan hilang. Closure seperti itu ditolak dengan `ArgumentError`
sebelum query berjalan, di grup, `when`, `unless`, `tap`, join, scope,
`whereHas`, `withCount`, dan `Schema.create`/`table`; di eager load sebelum
query relasinya, saat baris induknya sudah dibaca. Ambil nilainya sebelum
query:

```dart
final ids = await DB.table('members').where('team_id', 7).pluck('id');
final posts = await Post.query()
    .whereNested((q) => q.whereIn('user_id', ids).orWhere('public', true))
    .get();
```

### Kondisi OR
<!-- sha256:e989a64db15c -->

Bentuk `or…` berikut menggabungkan kondisinya dengan `OR`, seperti di
Laravel, pada `DB.table(...)` dan pada query model: `orWhere`, `orWhereIn`,
`orWhereNotIn`, `orWhereNull`, `orWhereNotNull`, `orWhereBetween`,
`orWhereNotBetween`, `orWhereColumn`, `orWhereLike`, `orWhereNotLike`,
`orWhereDate`, `orWhereYear`, `orWhereMonth`, `orWhereDay`,
`orWhereJsonContains`, `orWhereJsonLength`, `orWhereAny`, `orWhereAll`,
`orWhereNone`, `orWhereNot`, `orWhereExists`, `orWhereNotExists`,
`orWhereRaw`, `orHaving`, dan `orHavingRaw`. `DB.table(...)` juga punya
`orWhereVectorDistanceLessThan`; query model juga punya `orHas`,
`orDoesntHave`, `orWhereHas`, dan `orWhereDoesntHave`. Pada query model,
global scope dan soft delete ditambahkan setelah kondisi-kondisinya, yang
diberi tanda kurung bila memuat `OR`: `where(a).orWhereNull(b)` menjadi
`(a OR b IS NULL) AND deleted_at IS NULL`.

`whereAny([], ...)`, tanpa satu kolom pun, tidak cocok dengan baris mana pun,
seperti `whereIn` dengan list kosong; Laravel mengabaikan kondisinya.
`orWhereAny([], ...)` di belakang kondisi lain tidak menambah baris, jadi
diabaikan. `whereAll([], ...)` dan `whereNone([], ...)` berlaku untuk semua
baris.

<!-- include: packages/daravel/test/docs/database_examples_test.dart#or-conditions -->
```dart
final authors = [2];
// WHERE published = ? OR user_id IN (?)
final mine = await Post.query()
    .where(Post.cols.published.eq(true))
    .orWhereIn('user_id', authors)
    .get();
// The same condition, with the typed column, through orWhere.
final same = await Post.query()
    .where(Post.cols.published.eq(true))
    .orWhere(Post.cols.userId.inValues(authors))
    .get();
```
<!-- /include -->

### Menjual barang terakhir satu kali saja
<!-- sha256:b884e9f7e9d0 -->

Dua pembeli yang membaca `stock` pada saat yang sama sama-sama melihat 1,
jadi pengecekan di Dart sebelum update menjual barang itu dua kali. Taruh
syaratnya di dalam `UPDATE`: database memeriksa dan mengurangi dalam satu
langkah, pembeli demi pembeli.

<!-- include: packages/daravel/test/docs/database_examples_test.dart#conditional-decrement -->
```dart
Future<Order> placeOrder(User user, Product product, int quantity) =>
    DB.transaction(() async {
      final changed = await Product.query()
          .where(Product.cols.id.eq(product.id))
          .where(Product.cols.stock.gte(quantity))
          .decrement(Product.cols.stock, quantity);
      abortIf(changed == 0, 409, 'Not enough in stock.');

      return Order.create({
        'user_id': user.id,
        'total': product.price * quantity,
      });
    });
```
<!-- /include -->

`increment` dan `decrement` pada sebuah query mengembalikan jumlah baris yang
diubah, seperti di Laravel: di sini 1 bila stok cukup, dan 0 bila tidak
cukup (atau produknya sudah tidak ada). `abortIf` melempar exception,
sehingga transaksinya di-rollback dan tidak ada order yang tertulis. Tiga hal
lagi yang perlu diketahui:

- Validasi bahwa `quantity` minimal 1
  (`Rules.required().integer().min(1)`): angka negatif lolos dari syarat itu
  dan justru menambah stok.
- `product.decrement('stock')` pada sebuah model tidak punya syarat seperti
  itu.
- `product.stock` masih berisi nilai yang dibaca sebelumnya; `await
  product.refresh()` membaca nilai yang baru.

### Mengubah atau menghapus sebagian baris
<!-- sha256:b0d8ce17c8c8 -->

`update`, `increment`, `decrement`, dan `delete` pada sebuah query menulis
baris dari tabelnya sendiri yang akan dikembalikan `get()`: `limit` beserta
urutannya, `offset`, dan join ikut dihitung, pada `DB.table(...)`, pada query
model (termasuk soft delete, `restore`, dan `forceDelete`), dan pada query
relasi.

<!-- include: packages/daravel/test/docs/database_examples_test.dart#some-of-the-rows -->
```dart
// The oldest draft, and no other.
final deleted = await Post.query()
    .where(Post.cols.published.eq(false))
    .orderBy(Post.cols.id)
    .limit(1)
    .delete();
// The posts of one author, found through another table.
final published = await Post.query()
    .join('users', 'users.id', '=', 'posts.user_id')
    .where(User.cols.email.eq('budi@example.com'))
    .update({'published': true});
```
<!-- /include -->

| Database | Dengan limit | Dengan join |
| :-- | :-- | :-- |
| MySQL, MariaDB | `DELETE ... ORDER BY ... LIMIT` | `DELETE posts FROM posts INNER JOIN ...` |
| SQLite | baris menurut `_rowid_`-nya, dari sebuah subquery | sama |
| PostgreSQL | baris menurut `tableoid` dan `ctid`, dari subquery yang menguncinya | sama |

Yang tidak bisa dipenuhi oleh pernyataan SQL-nya melempar `UnsupportedError`,
dan tidak ada yang ditulis:

- `groupBy`, `having`, `union`, `fromSub`, `distinct` dengan limit atau
  offset, serta `lockForUpdate` atau `sharedLock` dengan join;
- limit atau offset dengan urutan menurut nomor kolom yang di-select
  (`orderByRaw('1')`), atau menurut alias yang di-select di samping sebuah
  agregat;
- pada join, nilai untuk kolom milik tabel lain
  (`update({'users.name': 'x'})`): hanya tabel milik query itu sendiri yang
  ditulis;
- di MySQL dan MariaDB, `offset`, limit dengan join, dan limit dengan urutan
  menurut alias yang di-select (`withCount`);
- di PostgreSQL, `rightJoin`.

Untuk kasus-kasus itu, baca dulu key-nya (`pluck('id')`), lalu tulis barisnya
dengan `whereIn('id', keys)`. Tabel SQLite yang dibuat `WITHOUT ROWID` tidak
punya `_rowid_`: limit atau join padanya menghasilkan `QueryException` yang
menyebut kolom itu. Urutan tanpa limit atau offset diabaikan, dan kolom yang
di-select hanya dibaca bila urutannya menyebut salah satunya.

Beberapa worker yang mengambil baris dengan `where(...).limit(10).update(...)`
pada saat yang sama mendapat baris yang berbeda. PostgreSQL memerlukan dua
pernyataan untuk penulisan dengan limit, offset, atau join, dalam satu
transaksi: yang pertama mengunci barisnya, yang kedua menulisnya. Di dalam
`DB.transaction`, keduanya berjalan dalam sebuah savepoint, dan tetap dihitung
sebagai satu query bila body tidak meng-`await`-nya. Penguncian itu
memerlukan `SELECT` pada tabelnya dan `UPDATE` pada paling sedikit satu kolomnya,
juga untuk `delete`: role yang hanya boleh menghapus mendapat `QueryException`
(`permission denied`). Dengan row level security, `delete` dengan limit melewati
baris yang tidak boleh di-update role itu menurut policy mana pun, tanpa error.

Tabel SQLite yang punya kolom sendiri bernama `_rowid_`, `rowid`, dan `oid`,
ketiganya, menutupi alamat barisnya: limit atau join padanya menghasilkan
`UnsupportedError`.

Dua hal tidak terlihat oleh query builder. Foreign table PostgreSQL
di atas tabel remote yang dipartisi punya alamat yang sama untuk baris dari
partisi yang berbeda. Dan fungsi yang di-select dan mengembalikan beberapa
baris (`unnest`) tidak dihitung: limit menghitung baris tabelnya. Dalam kasus
ini pun, tulis barisnya menurut key.

`insert`, `insertOrIgnore`, `insertGetId`, dan `upsert` menulis baris yang Anda
berikan. Kondisi pada query-nya tidak ikut menentukan, jadi query yang punya
`where`, `join`, `having`, `limit`, `offset`, `union`, atau `fromSub` ditolak
dengan `UnsupportedError`, sedangkan Laravel mengabaikannya. Isikan nilainya ke
barisnya, atau pakai `update()`:

```dart
await DB.table('items').upsert({'shop_id': 1, 'sku': 'a', 'stock': 3}, ['shop_id', 'sku']);
await DB.table('items').where('shop_id', 1).where('id', 7).update({'stock': 3});
```

MySQL dan MariaDB mengabaikan argumen kedua `upsert`, seperti di Laravel: baris
yang melanggar unique index mana pun pada tabelnya mengubah baris yang
ditemuinya di sana. Dengan unique index pada `sku` dan pada `barcode`,
`upsert(..., ['sku'])` untuk `sku` baru dengan `barcode` yang sudah terpakai
mengubah produk lain itu dan tidak menambah apa pun. PostgreSQL dan SQLite
menolaknya dengan `QueryException`. Bila tabelnya punya unique index kedua,
cari dulu barisnya, lalu pakai `insert()` atau `update()`.

`truncate()` mengosongkan tabelnya. Tabel yang dirujuk foreign key ditolak di
PostgreSQL, MySQL, dan MariaDB. Di PostgreSQL, `truncate(cascade: true)` ikut
mengosongkan tabel-tabel yang merujuknya, dengan semua baris di dalamnya, apa
pun `ON DELETE`-nya; Laravel melakukannya tanpa diminta. Tabel yang mewarisinya
(`INHERITS`) atau menjadi partisinya selalu ikut dikosongkan.

## Mencocokkan pola
<!-- sha256:feae048b6237 -->

`whereLike(column, pattern)` menyimpan baris yang kolomnya cocok dengan pola
`LIKE` (`%` untuk teks apa pun, `_` untuk satu karakter) dan mengabaikan
huruf besar-kecil, sejauh database melipatnya:

| Database | SQL | Huruf yang besar-kecilnya diabaikan |
| :-- | :-- | :-- |
| PostgreSQL | `LOWER(column::text) LIKE LOWER(?)`, dengan pola apa adanya | huruf yang dilipat oleh `LOWER()` milik database |
| MySQL, MariaDB | `LOWER(column) LIKE`, dengan pola dalam huruf kecil | huruf yang dilipat oleh `LOWER()` milik database |
| SQLite | `LIKE`, dengan pola apa adanya | hanya `A` sampai `Z` |

Kolom yang bukan teks, seperti angka, tanggal, atau `uuid`, dibandingkan
sebagai teksnya di semua database itu, begitu juga dengan `where('id', 'like',
'12%')`, yang membedakan huruf besar-kecil seperti `LIKE` milik database.

Di SQLite inilah yang ditulis Laravel 12 dan 13. `LIKE` bawaan SQLite hanya
melipat huruf ASCII, jadi `É` dan `é` adalah huruf yang berbeda di sana:
dari baris `'Élan'` dan `'élan'`, `whereLike('name', '%LAN')` menemukan
keduanya, `'Élan'` dan `'Él%'` hanya menemukan `'Élan'`, dan `'élan'` hanya
menemukan `'élan'`. Sebuah nilai selalu cocok dengan pola yang sama dengan
dirinya sendiri. Daravel tidak melipat huruf lain di SQLite: pencarian di
sana yang harus mengabaikan huruf besar-kecil di luar ASCII memerlukan kolom
yang dijaga aplikasi dalam huruf kecil, dicari dengan pola yang juga
diubahnya ke huruf kecil. Koneksi yang menyetel
`PRAGMA case_sensitive_like = ON` membuat bentuk ini juga membedakan huruf
besar-kecil ASCII. Sampai Daravel 1.28, SQLite membandingkan
`LOWER(column)` dengan pola yang diubah ke huruf kecil di Dart, dan
`LOWER()` di sana membiarkan `É` apa adanya, jadi nilai dengan huruf kapital
di luar ASCII tidak pernah cocok dengan dirinya sendiri.
PostgreSQL mengubah pola ke huruf kecil dengan `LOWER()` yang sama dengan
kolomnya (Laravel 12 dan 13 menulis `"column"::text ilike ?` di sana), jadi
kedua sisi melipat huruf yang sama, dan index pada `LOWER(column)`
melayani pencarian itu seperti sebelumnya. Dengan locale libc (provider
default), `LOWER()` mengikuti klasifikasi karakter (`LC_CTYPE`), bukan
urutan sortir (`LC_COLLATE`): di mana `LC_CTYPE` adalah `C` (atau `POSIX`),
`LOWER()` hanya melipat `A` sampai `Z`, jadi `É` dan `é` lalu menjadi huruf
yang berbeda, seperti di SQLite, dan sebuah nilai tetap cocok dengan pola
yang sama dengan dirinya sendiri. Locale ICU melipat menurut aturan ICU,
apa pun isi `LC_CTYPE`. Sampai Daravel 1.28 pola diubah ke huruf kecil
di Dart, jadi di sana nilai dengan huruf kapital di luar ASCII tidak cocok
dengan dirinya sendiri. Kolom dengan collation sendiri diubah ke huruf kecil
menurut collation itu, sedangkan pola menurut collation database: pada
kolom `COLLATE "C"` di database yang melipat `É`,
`whereLike('name', 'Élan')` tetap tidak menemukan baris `'Élan'`. Di sana,
berikan collation kolom itu kepada pola dalam SQL mentah:
`whereRaw('LOWER("name") LIKE LOWER(? COLLATE "C")', ['Élan'])`.

`whereNotLike` menyimpan baris lain yang kolomnya bukan `NULL`: kolom `NULL`
tidak cocok dengan bentuk mana pun (begitu juga `GLOB`). `orWhereLike` dan
`orWhereNotLike` menggabungkan dengan `OR`, pada `DB.table(...)` dan pada
query model, seperti di Laravel.

```dart
// Nama yang diawali ana, Ana, ANA...
await DB.table('users').whereLike('name', 'ana%').get();
// Hanya nama yang diawali Ana.
await DB.table('users').whereLike('name', 'Ana%', caseSensitive: true).get();
await DB.table('users').whereNotLike('email', '%@example.test').get();
```

`caseSensitive: true` membedakan huruf besar-kecil, dengan SQL yang ditulis
Laravel 12 untuk setiap database:

| Database | SQL | Pola |
| :-- | :-- | :-- |
| PostgreSQL | `LIKE` | apa adanya |
| MySQL, MariaDB | `LIKE BINARY` | apa adanya; dibandingkan per byte, jadi `_` adalah satu byte dan `é` dua |
| SQLite | `GLOB` | `%` menjadi `*`, `_` menjadi `?`, dan `*` serta `?` hanya cocok dengan dirinya sendiri |

Di SQLite hanya keempat karakter itu yang berubah, seperti
`prepareWhereLikeBinding` milik Laravel: backslash tidak meng-escape apa pun
(`\%` menjadi `\*`, sebuah backslash lalu teks apa pun), dan `[` memulai
kelas karakter `GLOB`. MySQL 8.4 menjawab dengan peringatan deprecation
(1287) untuk operator `BINARY`; query-nya tetap berjalan. Sampai Daravel
1.28, `caseSensitive: true` menulis `LIKE` biasa, yang mengabaikan huruf
besar-kecil di SQLite dan di collation bawaan MySQL dan MariaDB.

## Nama kolom dari input
<!-- sha256:b34ca2e1e567 -->

Nilai masuk ke binding; nama kolom masuk ke teks SQL, di-quote oleh
grammar, yang menolak karakter yang tidak semestinya ada di sebuah nama.
Nama kolom yang datang dari request (parameter `sort`) tetap bisa memilih
kolom apa pun yang ada, jadi periksa terhadap kolom yang Anda izinkan:

```dart
final sort = switch (request.query['sort']) {
  'name' => 'name',
  'created_at' => 'created_at',
  _ => 'id',
};
await DB.table('users').orderBy(sort).get();
```

`SqlIdentifier` menandai nama yang sudah diperiksa saat dibuat: nama polos
yang digabung dengan titik (`email`, `users.id`); selain itu melempar
`ArgumentError`. `SqlIdentifier` adalah `String`, jadi setiap parameter
kolom menerimanya, dan SQL-nya sama dengan SQL untuk string tersebut:

```dart
// Melempar ArgumentError untuk 'id; DROP ...'.
final column = SqlIdentifier(Config.get<String>('reports.sort'));
await DB.table('users').orderBy(column).get();
```

Lint opt-in `prefer_sql_identifier` (lihat README `daravel_lints`)
melaporkan argumen kolom yang bukan literal, bukan `const`, bukan pilihan di
antara literal, bukan kolom bertipe, dan bukan `SqlIdentifier`. Nama kolom
bertipe (`Post.cols.userId.name`, untuk `whereIn`, `whereNull`, dan method
lain yang menerima `String`) diterima seperti kolomnya. `DB.raw(...)` dan
method `*Raw` menyisipkan SQL-nya apa adanya; `RawExpression.sql` adalah
`SqlFragment`, sebuah `String` yang hanya dibuat oleh framework. Kedua tipe
ini bukan jaminan terhadap injection: nilai tetap masuk ke binding, yang
diperiksa oleh `no_sql_string_interpolation`.

`DB.raw(...)` juga bisa dipakai di tempat sebuah kondisi atau penulisan
menerima nilai, dengan binding-nya sendiri:

```dart
await DB.table('users').whereBetween('votes', 1, DB.raw('? * 2', [limit])).get();
await DB.table('users').whereMonth('born_at', DB.raw('MONTH(CURRENT_DATE)')).get();
await DB.table('users').update({'meta->votes': DB.raw('votes + 1')});
```

Begitu juga nilai `having` dan `whereJsonLength`, serta salah satu nilai
`whereIn`. Untuk path JSON dan di `whereJsonContains`, PostgreSQL menerima
`jsonb`: `DB.raw('to_jsonb(votes + 1)')`.

## Kolom JSON
<!-- sha256:7bd16be7c46c -->

`->` membaca dan menulis di dalam kolom JSON, di semua driver:

```dart
await DB.table('users').where('meta->lang', 'id').get();
await DB.table('users').orderBy('meta->lang').get();
await DB.table('users').whereJsonContains('meta->roles', 'admin').get();
await DB.table('users').where('id', 1).update({
  'meta->lang': 'en',
  'meta->flags': [1, 2],
});
```

Path hanya berisi key dan indeks biasa (`items[0]->id`); selain itu adalah error,
sama seperti kolom yang tidak valid. Update mempertahankan key lain dan tipe JSON
nilainya, juga pada kolom `NULL`. Path bersarang butuh induknya di PostgreSQL dan
MySQL, sama seperti Laravel; SQLite membuatnya.

`whereJsonContains` menerima sebuah nilai, list yang semua elemennya harus ada
(`['admin', 'editor']`), atau map yang harus menjadi bagian dari objeknya
(`{'address': {'city': 'Bandung'}}`), di SQLite juga. Baris yang kolom atau
path-nya `NULL` tidak cocok dengan kondisi itu maupun kebalikannya
(`not: true`).

Tanpa cast, kolom JSON di PostgreSQL terbaca sebagai map atau list yang
dimuatnya, dan begitu pula yang diterima client; di SQLite, MySQL, dan MariaDB
isinya teks, seperti di Laravel pada semua database. `Cast.json` pada model
menjadikannya map atau list di mana saja. `DOUBLE` di PostgreSQL adalah angka di
sini, dan di Laravel teks (`"1.5"`) sebelum PHP 8.4.

Satu kolom utuh menerima `Map` sebagai JSON di semua driver, pada `insert`,
`update`, `upsert`, dan binding, sehingga baris yang sama menyimpan hal yang
sama di SQLite saat test dan di MySQL saat production:

```dart
await DB.table('widgets').insert({'name': 'a', 'meta': {'k': 1}});
```

`List` menjadi array JSON di SQLite, MySQL, dan MariaDB. PostgreSQL punya
kolom array, sehingga `List` di sana menjadi array: untuk kolom JSON berikan
`jsonEncode(list)` atau model dengan `Cast.json`. Byte dimasukkan sebagai
`Uint8List` di semua driver. Query builder Laravel tidak mem-binding
keduanya (PDO tidak menerima array), sehingga kode Laravel memberikan
`json_encode(...)` atau memakai cast; keduanya menyimpan hal yang sama di
sini.

## Kolom biner
<!-- sha256:6fe8bf774cf3 -->

Kolom biner menyimpan byte dan dibaca sebagai `Uint8List`, sama seperti PDO di
Laravel mengembalikannya: `binary()` (`BLOB`, `BYTEA`), dan di MySQL serta MariaDB
juga `BINARY(n)` dan `VARBINARY(n)`, misalnya UUID yang disimpan dalam 16 byte.
Bind byte sebagai `Uint8List`: ia menjadi `BLOB` atau `BYTEA` di semua driver.
Di PostgreSQL itu berlaku di mana pun dalam query, juga di tempat yang tidak
punya kolom untuk memberi tahu server tipenya, seperti `length(?)`.

```dart
final id = Uint8List.fromList(uuidBytes);
await DB.table('devices').insert({'uuid': id});
final row = await DB.table('devices').where('uuid', id).first();
final bytes = row!['uuid']! as Uint8List;
```

Ekspresi dalam character set biner MySQL juga dibaca sebagai byte
(`UUID_TO_BIN()`, `UNHEX()`, `CAST(... AS BINARY)`); pilih teks sebagai gantinya
dengan `BIN_TO_UUID(uuid)`, `HEX(uuid)` atau `CAST(col AS CHAR)`.

Hanya `Uint8List` yang berupa byte. `List<int>` biasa adalah list: di MySQL dan
MariaDB ia dikirim sebagai teks JSON, sama seperti list lain. Di PostgreSQL ia
menjadi array, sesuai kebutuhan kolom `int[]` atau `= ANY(?)`; jika di-bind ke
kolom `bytea`, yang tersimpan adalah teks `{1,2,200}`. Salin dulu byte dari list
dengan `Uint8List.fromList`.

## Tabel tanpa sequence
<!-- sha256:e4a1385bc758 -->

Skema lama sering tidak punya auto-increment, dan kode Laravel menulis `MAX(id) + 1`.
Dua request yang melakukannya bersamaan membaca nilai maksimum yang sama. `LegacyKey`
membuat masing-masing menunggu yang sebelumnya:

```dart
final id = await LegacyKey.insert('kandidat', {'nama': nama});

await DB.transaction(() async {
  final id = await LegacyKey.next('kandidat');
  await DB.table('kandidat').insert({'id': id, 'nama': nama});
  await DB.table('kandidat_log').insert({'kandidat_id': id});
});
```

`next` melempar error di luar transaksi, karena key hanya tertahan sampai transaksi
berakhir. Kode Laravel di tabel yang sama tidak mengambil lock, jadi `insert` mencoba
lagi saat key sudah terpakai; hanya `insert` yang melakukannya, dan `next` Anda akan
gagal dengan `UniqueConstraintViolationException`. Di MySQL dan MariaDB, penulis yang
bersamaan bisa deadlock. `insert` mengulanginya sendiri, tetapi di dalam transaksi
Anda seluruh transaksi hilang, jadi berikan `attempts:`.

Bila database yang membuat key-nya, `insertGetId(row, idColumn: 'code')`
mengembalikannya. Di PostgreSQL dan SQLite hasilnya adalah isi `idColumn` pada baris
itu, termasuk key berupa teks atau nilai default; di MySQL dan MariaDB hasilnya selalu
`AUTO_INCREMENT` terakhir. Tabel tanpa kolom itu menolak insert-nya. Kecuali di
SQLite, bila `INTEGER PRIMARY KEY` tabel itu bernama lain: key itulah yang
dikembalikan.

## Kolom vector
<!-- sha256:a4dad9a2f804 -->

Di PostgreSQL dengan [pgvector](https://github.com/pgvector/pgvector) dan di MariaDB
11.7 atau lebih baru, kolom bisa menyimpan embedding, dan query bisa mengurutkan
berdasarkan jarak cosine. Nama dan SQL-nya sama dengan Laravel.
`ensureVectorExtensionExists` khusus PostgreSQL, dan MariaDB butuh driver `mariadb`,
bukan `mysql`.

```dart
await Schema.ensureVectorExtensionExists();

await Schema.create('documents', (table) {
  table.id();
  table.vector('embedding', dimensions: 1536);
  table.vectorIndex('embedding'); // HNSW, cosine
  table.tsvector('search').nullable(); // hanya PostgreSQL
});

final nearest = await Document.query()
    .whereVectorSimilarTo('embedding', queryVector, minSimilarity: 0.7)
    .limit(10)
    .get();
```

`whereVectorSimilarTo` menyisakan baris yang setidaknya semirip itu, yang terdekat
lebih dulu; berikan `order: false` untuk memakai urutan Anda sendiri.
`whereVectorDistanceLessThan`, `orderByVectorDistance`, dan `selectVectorDistance`
adalah bagian-bagiannya. `Cast.vector` membaca kolom sebagai `List<double>`.

`SELECT *` biasa juga membaca kolom ini. Di MariaDB, baris itu lalu berisi byte
vector-nya (float32 little-endian), yang dibaca `Cast.vector`; tanpa cast itu,
`selectVector` memberikan vector sebagai teks di sana (`[0.9,0.1,0]`), dibulatkan ke
enam digit signifikan:

```dart
final row = await DB.table('documents')
    .selectVector('embedding')
    .where('id', id)
    .first();
```

SQLite menyimpan kolom ini sebagai teks dan melewati index-nya, jadi migrasi tetap
berjalan di test, tetapi query jarak melempar error di sana. Di MySQL, `vector` hanya
menambah kolom: index dan query jarak tidak didukung.

## Satu statement per panggilan, dan skrip
<!-- sha256:eb67ba7d60a0 -->

`DB.select`, `DB.statement`, dan `DB.insertGetId` menjalankan tepat satu
statement, dengan atau tanpa binding, di setiap driver. SQL yang memuat
statement kedua (`SELECT 1; DROP TABLE users`) ditolak dengan
`QueryException` dan tidak ada yang dijalankan, sehingga nilai yang
terselip ke teks SQL tidak bisa menambahkan statement sendiri. `;` atau
komentar di akhir tetap boleh. `DB.insertGetId` memberi `null` bila SQL-nya tidak
menulis baris apa pun (`INSERT OR IGNORE`).

Skrip berisi beberapa statement, atau statement yang tidak bisa di-prepare
server, dijalankan lewat `DB.unprepared`, seperti `DB::unprepared` di
Laravel:

```dart
await DB.unprepared('''
  CREATE TABLE audit (id integer primary key, note text);
  CREATE INDEX audit_note ON audit (note);
''');
```

Di `DB.unprepared` tidak ada yang di-bind, jadi jangan pernah memasukkan
input ke SQL-nya; `dartisan lint` menandai interpolasi di sana seperti di
tempat lain.

Transaksi yang dimulai skrip atau procedure (`CALL`) harus berakhir di
panggilan yang sama; untuk transaksi yang mencakup beberapa panggilan, pakai
`DB.transaction`. Di luar `DB.transaction`, di PostgreSQL, MySQL, dan
MariaDB, panggilan yang membiarkan transaksi terbuka gagal, dan transaksinya
di-rollback: koneksinya ditutup dan tidak kembali ke pool. Di MySQL dan
MariaDB, query yang hanya mematikan autocommit berhasil, tetapi koneksinya
juga ditutup, dan log menyebutnya satu kali. Pada koneksi yang sejak dibuka
autocommit-nya mati, misalnya lewat `init_commands`, setiap panggilan di luar
`DB.transaction` adalah transaksi sendiri: panggilan yang berhasil diikuti
`COMMIT`, dan yang ditulis panggilan yang gagal di-rollback. Koneksi yang
autocommit-nya dinyalakan oleh sebuah query ditutup sesudahnya. SQLite punya satu
koneksi, dan di sana transaksinya tetap terbuka untuk query berikutnya, juga
query dari request lain, kecuali bila skrip yang memulainya gagal: saat itu
transaksinya di-rollback.

Placeholder di SQL mentah yang memakai binding (`?`, `:name`) dicari dengan
pemindaian yang mengenal tanda kutip, tetapi tidak mengenal escape backslash
MySQL (`'it\'s'`) atau komentar: di SQL seperti itu, jangan menulis literal
ber-`\'` atau `:name` di dalam komentar, dan kirim nilai sebagai binding.

Di PostgreSQL `?` juga operator milik `jsonb`. Tulis sebagai `??` di SQL mentah,
seperti dengan PDO di Laravel; `??|` dan `??&` adalah `?|` dan `?&`:

```dart
await DB.table('users').whereRaw("meta ?? 'admin' AND id = ?", [42]).get();
```

- MySQL dan MariaDB memeriksa setiap teks statement baru yang dikirim tanpa
  binding dengan sebuah prepare yang langsung ditutup, lalu mengingat teks
  yang sudah diperiksa sebuah koneksi (256 per koneksi, masing-masing
  sampai 4 096 karakter). Teks yang berulang tidak menambah biaya; teks
  yang pertama kali muncul di sebuah koneksi menambah satu perjalanan
  pulang-pergi, jadi kirim nilai sebagai binding, bukan di dalam teks.
  `SET`, `CALL`, atau `EXECUTE` (dan statement majemuk MariaDB di luar
  routine: `BEGIN NOT ATOMIC`, `IF`, `CASE`, `WHILE`, `LOOP`, `REPEAT`,
  `FOR`) membuat koneksi memeriksa teksnya lagi, karena `sql_mode` dan
  character set mengubah cara teks dipecah; begitu juga statement yang
  tidak diterima protokol prepared (1295), kecuali kontrol transaksi,
  savepoint, penguncian tabel, dan sejenisnya. Trigger atau stored function yang
  mengubah `sql_mode` tidak terdeteksi: jangan ubah mode di dalamnya.
- PostgreSQL sudah menolak statement kedua (`42601`).
- SQLite juga menolaknya. Laravel di SQLite menjalankan statement pertama
  dari SQL seperti itu dan membuang sisanya tanpa error; Daravel
  menolaknya.

## Error query
<!-- sha256:4120bc649ad2 -->

Query yang ditolak database melempar `QueryException`, berisi `sql`,
`bindings`, `connectionName`, dan error asli driver di `previous`. Baris
yang ditolak unique index atau primary key melempar subkelasnya,
`UniqueConstraintViolationException` (SQLite, PostgreSQL `23505`,
MySQL/MariaDB `1062`), seperti di Laravel, dan seperti Laravel pula ia
menjadi 500 bila tidak ditangkap. Rule `unique` menjawab 422 sebelum insert;
exception ini menangani dua request yang sama-sama lolos pengecekan itu:

<!-- include: packages/daravel/test/docs/database_examples_test.dart#unique-violation -->
```dart
try {
  await User.create({'email': email, 'name': name});
} on UniqueConstraintViolationException {
  throw ValidationException.withMessages({
    'email': 'The email has already been taken.',
  });
}
```
<!-- /include -->

`createOrFirst(attributes, values)` membuat barisnya atau, bila request lain
sudah membuatnya lebih dulu, mengembalikan baris itu; `firstOrCreate` dan
`updateOrCreate` memakainya, seperti di Laravel 12. Di dalam transaksi,
insert-nya berjalan dalam savepoint, sehingga insert yang ditolak tidak
membatalkan transaksi (PostgreSQL akan membatalkannya bila tidak begitu).
Observer `created` atau `saved` termasuk dalam proses create itu, seperti di
Laravel: bila insert milik observer melanggar unique index, di luar transaksi
baris barunya tetap ada dan dikembalikan sebagai baris yang sudah ada,
sedangkan di dalam transaksi savepoint-nya menghapus baris itu dan
exception-nya dilempar.

Berbeda dengan Laravel, pesannya mempertahankan placeholder `?` dan hanya
baris pertama dari error driver, sehingga nilai binding (hash password,
email) tidak masuk log; kata-kata database sendiri masih bisa menyebut
nilai yang bentrok (`Duplicate entry` di MySQL, detail di PostgreSQL).

Di MySQL dan MariaDB, `previous` dari error yang dikirim server adalah
`MySQLServerException`, dengan nomor dari server di `errorCode`; error yang
dimunculkan client wire itu sendiri adalah `MySQLClientException`
(`MySQLProtocolException` untuk balasan yang tidak bisa dibacanya). Kelas
ini diekspor oleh `package:daravel_mysql`. Sampai 1.28 kelas-kelas itu
adalah kelas dari `package:mysql_dart`. Sejak 1.29.0 client itu menjadi
bagian dari `daravel_mysql`, sehingga pengecekan yang ditulis dengan kelas
mysql_dart, dengan `import 'package:mysql_dart/exception.dart'`, tidak lagi
cocok: import kelasnya dari `package:daravel_mysql/daravel_mysql.dart`
sebagai gantinya.

<!-- include: packages/daravel_mysql/test/guide_examples_test.dart#mysql-error-code -->
```dart
try {
  await DB.table('orders').insert(row);
} on QueryException catch (e) {
  if (e.previous case MySQLServerException(errorCode: 1452)) {
    throw ValidationException.withMessages({
      'customer_id': 'The selected customer id is invalid.',
    });
  }
  rethrow;
}
```
<!-- /include -->

## Saat server database mati
<!-- sha256:dbdb50dbc2f7 -->

Server database yang tidak bisa dijangkau adalah gangguan, bukan bug di aplikasi.
Query, atau awal sebuah transaksi, saat itu melempar
`DatabaseUnreachableException`, sebuah `QueryException` dengan error dari driver
di `previous`:

| Server | Yang termasuk |
|---|---|
| semuanya | koneksi yang ditolak, di-reset, atau terputus, tidak ada rute ke host, login yang tidak selesai dalam `DB_CONNECT_TIMEOUT` |
| PostgreSQL | `57P01`, `57P02`, `57P03` (sedang berhenti, crash, sedang mulai); PgBouncer yang kehilangan servernya, atau mengakhiri query karena `query_timeout`, selagi sebuah statement berjalan |
| MySQL, MariaDB | 1053 (sedang berhenti), 1927, 3169, dan 4031 (sesinya diakhiri), serta koneksi yang terputus, yang di klien C bernomor 2006 dan 2013 |
| SQLite | tidak ada: SQLite tidak punya server. Database yang busy atau locked berarti ada transaksi lain (`attempts:`), dan file yang tidak bisa dibuka adalah kesalahan konfigurasi |

Server yang ada tetapi kehabisan koneksi tidak dianggap mati: pool yang masih
punya koneksi lain menunggu koneksi itu, dan pool yang tidak punya sama sekali
melempar [`PoolExhaustedException`](operations.md#koneksi-database), yang juga menjadi `503`.

Panggilan yang sedang menunggu koneksi dari pool saat server mati menerima error
yang sama setelah `DB_CONNECT_TIMEOUT`, bukan kabar bahwa pool penuh (dengan
`DB_PGSQL_CLIENT=package` masih begitu). Windows butuh sekitar dua detik untuk
menolak koneksi ke port yang tidak didengarkan siapa pun, jadi di sana gangguan
baru terlihat lebih lambat daripada di Linux.

Host yang kehilangan listrik atau jaringan tidak menutup koneksi apa pun, dan
firewall bisa melupakan koneksi yang diam. Karena itu sistem operasi mengawasi
koneksinya (TCP keep-alive): setelah 30 detik tanpa sepatah kata ia meminta tanda
hidup dari sisi sana, tiga kali, berjarak sepuluh detik, dan apa yang dikirim
tetapi tidak diterima dalam satu menit ia hentikan (Windows lebih cepat). Sekitar
satu menit setelah server hilang, semua yang menunggu di koneksi itu
mengetahuinya, juga penulisan di MySQL yang tidak dibatasi timeout apa pun. Yang
menjawab adalah sistem operasi di sana, bukan servernya, jadi statement yang lama
tidak terpotong. (Di Linux, server yang ada tetapi selama satu menit tidak
mengambil apa pun dari yang masih harus dikirim Daravel juga dianggap hilang.)
Koneksi Redis diawasi dengan cara yang sama. Yang tidak: koneksi dari
`DB_PGSQL_CLIENT=package`, dari `LISTEN`, dan dari kunci `migrate`, serta semua
koneksi tanpa TLS bila native core milik Daravel yang melayani
(`DARAVEL_ENGINE=native`). Semuanya memakai waktu bawaan sistem, dua jam di
Linux.

Request yang tidak menangkapnya dijawab `503` dengan `Retry-After` dan
`{"message": "Service Unavailable"}`, sama seperti saat pool penuh atau Redis
mati, dan log mendapat satu baris per detik untuk setiap koneksi, dengan jumlah
sisanya di `suppressed`. Selama gangguan berlangsung, stack trace-nya hanya ikut
sekali per menit.

Kesalahan konfigurasi tetap `500`, dengan pesan asli dari server di log, karena
menunggu tidak akan memperbaikinya: password yang salah, database yang tidak
dikenal, user tanpa hak akses, nama host yang tidak ada. Nama host yang berhenti
dikenali setelah aplikasi pernah terhubung dianggap mati: container yang
dihentikan ikut membawa namanya.

- **Setelah `503`, tidak ada yang tersimpan dari statement yang gagal atau dari
  transaksinya; penulisan di luar transaksi yang koneksinya terputus setelah
  dikirim, atau `COMMIT` tanpa jawaban, mungkin sudah terjadi dan menjadi `500`
  tanpa `Retry-After`.** Yang pertama melempar `UnknownWriteException` dan
  `COMMIT` dari `DB.transaction` melempar
  [`UnknownCommitException`](#saat-tidak-ada-yang-tahu-apakah-sudah-di-commit):
  periksa dulu apakah datanya sudah ada sebelum mengulang.
- **Yang sudah disimpan request itu sebelumnya**, di statement atau transaksi
  lain, tetap tersimpan setelah `503`, dan request yang dikirim ulang akan
  menulisnya lagi. Taruh semua penulisan sebuah request dalam satu transaksi,
  atau jadikan route-nya [`.idempotent()`](routing.md#percobaan-ulang-yang-aman).
- **Transaksi yang berakhir sebelum `COMMIT`-nya sendiri** menjadi `500` bila
  koneksinya kemudian terputus: aplikasi mengirim `COMMIT` sendiri, atau, di
  MySQL dan MariaDB, statement yang meng-commit (`CREATE`, `ALTER`,
  `TRUNCATE`). Begitu juga bila statement itu tidak mendapat jawaban. Beberapa
  kasus menjadi `500` walaupun tidak ada yang tersimpan, karena tidak ada yang
  bisa memastikannya: di MySQL dan MariaDB setelah `CALL` atau `EXECUTE`,
  setelah script yang tidak bisa dibaca dengan pasti, saat `autocommit` mati,
  dan di belakang proxy yang tidak meneruskan apakah transaksi masih terbuka.
- **Sesuatu yang tersimpan di koneksi lain di dalam sebuah transaksi**, lewat
  satu penulisan di sana, lewat skrip atau procedure (juga yang gagal di tengah
  jalan), atau lewat transaksi tersendiri yang sudah di-commit, tidak ikut
  di-rollback. Gangguan pada transaksi yang membungkusnya lalu menjadi
  `500`. Begitu juga setelah penulisan di sana yang melewati batas waktu
  (`DB_QUERY_TIMEOUT`) dan server tidak menyatakan sudah menghentikannya.
  Penulisan ke tabel cache `database` tidak dihitung.
- **View yang memanggil function yang menulis** tidak terlihat: `SELECT` dari
  view itu di luar transaksi dianggap hanya membaca, dan koneksinya yang
  terputus menjadi `503`. `SELECT` yang memanggil function seperti itu secara
  langsung dihitung sebagai penulisan.
- **Gangguan setelah commit** juga menjadi `500`, karena datanya sudah tersimpan:
  di `DB.afterCommit`, saat job yang menunggu commit dimasukkan ke antrean, atau
  saat menyimpan session database dari request selain `GET`.
- **Job** yang mengalaminya gagal pada percobaan itu, seperti dengan error lain.
  Worker yang tidak bisa mengambil job akan menunggu dan tidak menghitung apa pun.
  Setelah job seperti itu ia juga menunggu ([Background](background.md#percobaan-timeout-dan-retry_after)).

`on QueryException` juga menangkapnya. Sebutkan lebih dulu bila perlu
penanganan lain, misalnya menampilkan isi cache yang masih ada. Driver buatan
sendiri mengimplementasikan `UnreachableErrors` untuk menyatakan error mana saja
yang berarti demikian.

## Mengakhiri transaksi dengan SQL
<!-- sha256:ffc1e5c7a1af -->

Selesaikan body `DB.transaction` untuk commit, dan lempar exception untuk
rollback. Untuk rollback tanpa error bagi pemanggil, lempar exception buatan
sendiri dan tangkap di luar transaksinya:

```dart
try {
  await DB.transaction(() async {
    // ...
    if (isDryRun) throw const DryRun();
  });
} on DryRun {
  // Rolled back.
}
```

Body yang mengirim `COMMIT` atau `ROLLBACK` (`ABORT` di PostgreSQL) sebagai SQL,
juga di dalam skrip `DB.unprepared`, sudah mengakhiri transaksinya sendiri. Sesudah
itu

- `attempts:` tidak mengulang body itu, apa pun error yang muncul kemudian,
- akhir yang terakhir yang menentukan. Setelah `COMMIT`, `DB.transaction` melaporkan
  berhasil dan callback `DB.afterCommit` berjalan. Setelah `ROLLBACK`,
  `DB.transaction` melempar `StateError` yang menyebut statement-nya dan callback
  `DB.afterRollback` berjalan, sebab yang sudah hilang tidak boleh dikira tersimpan.
  `COMMIT` tanpa transaksi yang terbuka tidak menyimpan apa pun: `ROLLBACK; COMMIT`
  dihitung sebagai `ROLLBACK`. Begitu pula `COMMIT; ROLLBACK`, walaupun
  `COMMIT`-nya sudah menyimpan,
- `ROLLBACK` membawa serta callback yang didaftarkan sebelumnya, apa pun yang
  menyusul: `ROLLBACK; BEGIN; ...; COMMIT` dilaporkan berhasil, tetapi untuk yang
  didaftarkan sebelum skrip itu, callback `DB.afterRollback` yang berjalan, dan
  callback `DB.afterCommit` tidak.

Di MySQL dan MariaDB, `CREATE`, `ALTER`, `DROP`, `TRUNCATE`, dan sejenisnya sudah
menyimpan yang dikerjakan sebelumnya, jadi `ROLLBACK` sesudahnya tidak menemukan
apa pun untuk dibatalkan dan menjadi error itu walaupun pekerjaannya tersimpan.

Error yang sama muncul setelah `COMMIT` yang dijawab PostgreSQL dengan `ROLLBACK`
karena statement sebelumnya gagal, dan bila tidak ada yang tahu bagaimana
transaksinya berakhir: bila diakhiri oleh procedure MySQL atau MariaDB, atau oleh
blok MariaDB (`BEGIN NOT ATOMIC ... END`) yang berisi `ROLLBACK`.

Bila skrip gagal di tengah jalan dan body menangkap error-nya, yang menentukan
adalah sampai di mana skrip itu berjalan. Hanya SQLite dan
`DB_PGSQL_CLIENT=package` yang tidak memberitahukannya. Jadi di sana, bila skripnya
berisi `ROLLBACK` dan `BEGIN`, error itu muncul juga bila `ROLLBACK`-nya belum
tercapai.

**`StateError` itu dan callback `DB.afterRollback` tidak berarti bahwa tidak ada yang
tersimpan.** Yang disimpan oleh `COMMIT` sebelumnya tetap ada, begitu juga yang
dikerjakan skrip setelah `ROLLBACK`-nya, dan penulisan di koneksi lain. Hanya yang
ditulis di transaksi yang dimulai sendiri oleh body itu dan dibiarkan terbuka
(`ROLLBACK AND CHAIN`, `ROLLBACK; BEGIN`) yang dibatalkan bersama error-nya. Periksa
datanya sebelum mengerjakan ulang. Hal yang sama berlaku di PostgreSQL dan SQLite
bila sebuah statement gagal setelah `COMMIT` milik body itu sendiri: pemanggilannya
berakhir dengan error itu, juga bila body menangkapnya. Laporan berhasil pun tidak
berarti semuanya ada: dari `ROLLBACK; BEGIN; ...; COMMIT` hanya bagian kedua yang
tersimpan.

`ROLLBACK TO` ke savepoint Anda sendiri tidak mengakhiri apa pun, tetapi savepoint
yang dibuat sesudahnya ikut hilang. Bila ada `DB.transaction` yang dimulai di
antaranya, transaksi itu gagal. Di `DB.transaction` yang berada di dalam
`DB.transaction` lain, `COMMIT` atau `ROLLBACK` sebagai SQL juga mengakhiri
transaksi luarnya, jadi keduanya gagal.

Empat hal tidak terlihat atau tidak ditolak:

- Procedure yang mengakhiri transaksi lalu memulai yang baru tampak seolah tidak
  berbuat apa-apa. Begitu juga `ROLLBACK AND CHAIN` di dalam teks yang dijalankan
  `EXECUTE` di MySQL dan MariaDB. Body-nya bisa dilaporkan berhasil, dan bisa
  diulang.
- Yang ditulis body setelah `COMMIT` atau `ROLLBACK`-nya sendiri, tanpa `BEGIN` di
  antaranya, langsung tersimpan dengan `DB_PGSQL_CLIENT=package` dan di SQLite.
  Data itu tetap ada walaupun body atau `DB.transaction` kemudian melempar error.
  Client PostgreSQL milik Daravel dan driver untuk MySQL dan MariaDB menolak
  penulisan seperti itu.
- Migrasi boleh mengakhiri transaksinya dan tetap berjalan ([di atas](#migrasi)).
  Migrasi itu tetap dicatat, juga bila `ROLLBACK`-nya membuang baris. Itu berlaku
  juga untuk `DB.transaction` di koneksi lain yang dibukanya.
- Di test yang berjalan di dalam transaksi, setiap `DB.transaction` milik aplikasi
  adalah savepoint. Yang mengirim `COMMIT` atau `ROLLBACK` gagal di sana, dengan
  error yang berbeda dari di server.

## Mengulang transaksi
<!-- sha256:40cc48b900fc -->

```dart
await DB.transaction(() async {
  // ...
}, attempts: 5);
```

Deadlock dan kegagalan serialisasi (juga error busy dan locked di SQLite)
menjalankan seluruh callback lagi. Jika exception mengimplementasikan
`TransactionFailure`, Daravel memeriksa apakah `cause`-nya termasuk salah
satu error tersebut. Di antara
percobaan ada jeda acak 2 sampai 250 ms tanpa memegang koneksi, sehingga isolate
yang bertabrakan tidak bertabrakan lagi. Clock test yang dibekukan langsung
mengulang.

Callback tidak dijalankan lagi bila hasil kerjanya mungkin sudah ada: setelah
`COMMIT` atau `ROLLBACK` di dalamnya, atau di MySQL dan MariaDB perubahan skema; setelah
penulisan atau `COMMIT` di dalamnya yang jawabannya hilang, di koneksi mana
pun, juga bila callback menangkap error itu; dan bila error-nya berasal dari
pekerjaan setelah commit. `CALL` tidak dihitung, jadi procedure yang
meng-commit jangan ditaruh di transaksi dengan `attempts:`. Penulisan di koneksi
lain yang sudah dikonfirmasi juga tidak dihitung: penulisan itu terjadi sekali
untuk setiap percobaan.

Muat model yang Anda ubah di dalam callback. Rollback membatalkan baris di
database, bukan objeknya: model yang dimuat di luar dianggap sudah tersimpan
setelah percobaan pertama, sehingga pada percobaan kedua `save()` tidak menemukan
apa pun untuk ditulis dan transaksi di-commit tanpa perubahan itu, sedangkan
`n = n + 1` terhitung dua kali.

Di MySQL dan MariaDB, deadlock (juga error 1206, tabel lock yang penuh, dan error
1020 di MariaDB 11.6 ke atas, saat baris sudah berubah sejak transaksi pertama
kali membaca) membatalkan seluruh transaksi.
Karena itu, tangkap error-nya di luar `DB.transaction`, bukan di dalamnya: setelah
error itu, semua statement berikutnya di dalam callback gagal, begitu juga
commit-nya. Lock wait timeout (1205) hanya membatalkan statement-nya, kecuali
server berjalan dengan `innodb_rollback_on_timeout`: maka sama seperti deadlock.
Di belakang proxy yang tidak meneruskan apakah sebuah transaksi masih terbuka,
Daravel tidak bisa tahu bahwa server sudah membatalkannya, dan yang ditulis
callback setelah menangkap 1205 itu bisa tersimpan tanpa bagian yang lain: dengan
setelan itu dan proxy seperti itu, tangkap juga di luar `DB.transaction`.

`query.poolWait` pada `DB.listen` adalah waktu menunggu koneksi, terpisah
dari `query.time`: nilai tinggi berarti pool terlalu kecil, bukan database
yang lambat. Nilainya nol di dalam transaksi, yang memegang koneksinya
sendiri, dan di SQLite; `query.poolWaitMeasured` bernilai true hanya bila
driver ber-pool mengukurnya.

### Saat tidak ada yang tahu apakah sudah di-commit
<!-- sha256:44fe7d6e6b1b -->

Koneksi bisa putus setelah `COMMIT` dikirim dan sebelum server menjawab.
Database lalu memiliki seluruh transaksi atau tidak sama sekali, dan aplikasi
tidak bisa tahu yang mana. Di PostgreSQL, MySQL, dan MariaDB, `DB.transaction`
melempar `UnknownCommitException` untuk itu. Error ini juga termasuk class yang
dipakai driver untuk koneksi yang putus, jadi kode yang menangkap class itu
tetap menangkapnya.

```dart
try {
  await DB.transaction(() => placeOrder(number));
} on UnknownCommitException {
  // Ada: sudah di-commit. Tidak ada: mungkin belum.
  if (!await DB.table('orders').where('number', number).exists()) {
    rethrow;
  }
}
```

Cari baris yang ditulis transaksi itu dengan kunci milik Anda sendiri, lalu
putuskan. Baris yang ada sudah pasti: transaksinya sudah di-commit. Baris yang
tidak ada belum pasti: server mungkin masih mengerjakan `COMMIT` itu, misalnya
menunggu replika, dan selama server belum mengakhiri koneksi itu barisnya masih
bisa muncul. Jadi jangan membatalkan apa pun hanya karena
barisnya tidak ada. Periksa lagi nanti, atau pasang unique index pada kunci itu
dan ulangi pekerjaannya: pengulangan itu berhasil mengerjakannya, atau gagal
dengan `UniqueConstraintViolationException` karena pekerjaannya sudah selesai.

- `attempts:` tidak menjalankan body lagi: hasil kerjanya mungkin sudah ada.
  Karena alasan yang sama, beri pekerjaan yang diulang dari luar (job dengan
  `tries`, client yang mengirim ulang request-nya) kunci seperti itu juga.
- Route dengan [`.idempotent()`](routing.md#percobaan-ulang-yang-aman) tidak
  menjalankan handler-nya lagi untuk `Idempotency-Key` yang sama. Pengulangan
  mendapat `409` yang meminta client mencari tahu dulu, atau jawaban handler itu
  bila transaksinya dibuka oleh handler sendiri.
- Callback `afterCommit` tidak dijalankan. Email tentang pesanan yang tidak ada
  lebih buruk daripada email yang tidak terkirim, dan Anda bisa mengirimnya
  setelah tahu hasilnya.
- Callback `afterRollback` dijalankan. Callback ini mengembalikan apa yang
  dipegang transaksi di luar database, misalnya lock dari unique job, yang tanpa
  itu tertahan sampai kedaluwarsa. Jangan menghapus sesuatu yang dimiliki
  sebuah baris (misalnya file) di sana: callback tidak diberi tahu mengapa ia
  dijalankan, dan barisnya masih bisa muncul. Lakukan itu di tempat Anda
  menangkap error-nya, dan jangan untuk error ini. Media library membiarkan
  file-nya dan menyebutkannya di log.
- Listener mendapat `DbTransactionRolledBack` (`TransactionRolledBack`), supaya
  setiap awal punya akhir. `error`-nya adalah `UnknownCommitException` itu.

Server yang menolak `COMMIT` (constraint yang ditunda, kegagalan serialisasi)
sudah melakukan rollback, dan server yang sudah mengonfirmasinya sudah
melakukan commit, juga bila koneksinya putus tepat setelah itu. Satu penulisan
di luar transaksi yang koneksinya putus sama tidak pastinya: ia melempar
`UnknownWriteException`, dan route dengan `.idempotent()` juga tidak menjalankan
handler-nya lagi untuk itu.

## Transaksi yang tertinggal terbuka
<!-- sha256:b59184ff473d -->

Koneksi yang pemiliknya berhenti di tengah transaksi tetap terbuka di server,
menganggur di dalam transaksi itu, dan tetap memegang lock barisnya: server
baru melakukan rollback saat koneksi ditutup. Membunuh isolate tidak menutup
socket-nya selama prosesnya masih hidup, sehingga worker isolate yang dibunuh
di tengah transaksi memblokir semua penulisan berikutnya ke baris yang
disentuhnya.

`DB_IDLE_TRANSACTION_TIMEOUT` (detik, tidak di-set secara default) meminta
server mengakhiri session seperti itu, pada setiap koneksi pool:
`idle_in_transaction_session_timeout` di PostgreSQL dan
`idle_transaction_timeout` di MariaDB (10.3+). MySQL tidak punya pengaturan
seperti ini dan mengabaikannya (`dartisan doctor` menyebutkannya). Set nilainya
di atas jeda terlama yang dibuat kode Anda sendiri di dalam transaksi, karena
server juga memutus transaksi sah yang menganggur lebih lama dari itu.

Supervisor yang membunuh isolate sendiri dapat langsung mengakhiri session
isolate itu: `DB.manager.openSessions()` mendaftar sesi dari koneksi yang
terbuka, yang dilaporkan worker sebelumnya, dan driver yang
mengimplementasikan `SessionTerminatingDriver` (PostgreSQL, MySQL, dan
MariaDB) mengakhirinya dengan `terminateSession(id)` (`pg_terminate_backend`,
`KILL CONNECTION`) dari koneksinya sendiri. `daravel_horizon` melakukan
keduanya.

Sebuah id hanya diakhiri selama masih menunjuk sesi yang dilaporkan, karena
server memberikan nomor yang sama lagi setelah sesinya selesai:

- PostgreSQL: setiap koneksi menambahkan tag pada `application_name`-nya
  (`daravel #1f2e3d4c5b6a`, setelah `applicationName`), yang tetap sama
  selama koneksi hidup (reset sesi memasangnya lagi), dan sebuah id memuat
  pid backend, waktu mulai backend, dan nama itu, seperti yang dibaca
  kembali tepat setelah tag dipasang: koneksi yang backend-nya terbaca
  dengan nama lain (pooler transaction menyerahkan pembacaan itu ke backend
  lain) tidak didaftar, dan tidak pernah diakhiri. Satu statement mengakhiri
  backend hanya bila ketiganya masih cocok. Backend yang mulai pada waktu
  itu tetapi kini membawa nama lain sedang melayani klien lain, seperti di
  belakang pooler semacam PgBouncer: tidak ada sesi koneksi itu yang
  diakhiri, saat itu maupun sesudahnya, dan supervisor mencatat satu
  peringatan tentangnya. Statement itu sendiri yang memberi tahu bahwa
  namanya berubah, sehingga tidak ada statement kedua yang bisa menahan
  peringatan itu.
- MySQL dan MariaDB: sebuah id memuat id koneksi, identitas server
  (`@@server_uuid`, di MariaDB `@@server_uid`), tag koneksi, dan user seperti yang ditampilkan process list (user bernama
  `service@tenant` dibandingkan utuh). Setiap koneksi mengirim tag-nya
  sebagai connection attribute `daravel_tag`. Pemeriksaan dan
  `KILL CONNECTION` berjalan pada satu koneksi, dipegang dari pemeriksaan
  pertama hingga `KILL`, dan identitas server dibaca di koneksi itu tepat
  sebelum `KILL`: ada koneksi user itu yang memegang id tersebut, koneksi
  itu membawa tag-nya, dan servernya sama. Tag hanya bisa diperiksa bila
  server menampilkan connection attribute kepada akun itu
  (`performance_schema`, aktif secara default di MySQL, nonaktif di
  MariaDB): di tempat lain id berisi `-` sebagai ganti tag, dan sesi
  seperti itu tidak pernah di-kill, karena setelah server restart id, user,
  dan server yang sama bisa menunjuk koneksi klien lain; driver memberi
  peringatan bahwa sesi itu dibiarkan karena kepemilikannya tidak bisa
  dibuktikan. Di MariaDB, aktifkan `performance_schema` (dan izinkan akun
  membacanya) agar sesi worker yang dibunuh bisa diakhiri. `KILL` dikirim
  sebagai teks, tanpa prepare, dan `proceed` ditanyakan sekali lagi saat
  statement itu ditulis; setiap pemeriksaan dan `KILL` menunggu paling lama
  timeout statement (`DB_QUERY_TIMEOUT`) ditambah 5 detik, lalu koneksinya
  ditutup alih-alih diinterupsi dari koneksi lain.

Supervisor server (`APP_ISOLATES` lebih dari 1) juga melakukannya. Setiap
worker HTTP melaporkan sesinya kira-kira sekali per detik. Saat supervisor
membunuh worker (worker tidak siap dalam ready timeout, atau drain-nya pada
rolling restart atau saat berhenti melewati `SHUTDOWN_TIMEOUT`) atau worker
crash, isolate utama meminta server mengakhiri sesi-sesi itu dari koneksinya
sendiri, yang dibuka saat itu dari konfigurasi aplikasi: satu koneksi per
database, dan sesi-sesinya diakhiri satu per satu, juga lintas worker yang
dibunuh bersamaan, jadi sediakan satu koneksi lebih banyak daripada yang
dipakai worker. Koneksi yang tidak menjawab dalam 5 detik membiarkan sesi
lain dari database-nya, dan pengakhiran berikutnya di koneksi itu menunggu
hingga 10 detik lagi: jawaban pada waktu itu, termasuk reassignment, tetap
diperhitungkan; setelahnya tidak ada lagi yang diakhiri di koneksi itu,
dengan peringatan. `done` milik supervisor (dan stop-nya) selesai setelah
semuanya selesai; pengakhiran yang masih berjalan saat itu diminta tidak
mengakhiri apa pun, dan ditunggu 5 detik lagi. Pengakhiran MySQL atau
MariaDB menanyakannya tepat saat `KILL`-nya ditulis; pengakhiran PostgreSQL
ditanya sebelum statement-nya diserahkan ke client, yang bisa mengirimnya
sesaat kemudian, setelah `done`. Statement itu memeriksa
backend milik worker yang dibunuh saat membacanya (pid, waktu mulai, dan
tag-nya harus cocok semua), jadi backend yang mulai sesudahnya tidak
diakhiri. Hanya pid yang dipakai ulang tepat di antara pembacaan itu dan
sinyalnya yang masih bisa kena, celah yang dibiarkan terbuka oleh
PostgreSQL sendiri. Saat
serving berakhir, tidak ada lagi yang
diakhiri, dan koneksinya ditutup setelah pengakhiran yang sedang berjalan
selesai (paling lama 10 detik). Worker melapor sekali lagi saat berhenti,
setelah koneksinya ditutup, sehingga yang sudah tertutup saat drain tidak
diakhiri; koneksi `LISTEN` PostgreSQL tetap dilaporkan sampai
langganannya dibatalkan. Koneksi yang dibuka kurang dari satu laporan
sebelum worker dibunuh tidak diketahui, dan lock file SQLite hanya lepas
saat proses di-restart (supervisor mencatat peringatan yang menyebut
koneksinya), jadi `DB_IDLE_TRANSACTION_TIMEOUT` tetap berguna sebagai jaring
pengaman. `Supervisor` yang Anda buat sendiri melakukannya jika diberi
`terminateSession`; teruskan `proceed`-nya, agar pengakhiran yang masih
berjalan saat supervisor berhenti tidak mengakhiri apa pun:

```dart
Supervisor(
  factory,
  options,
  terminateSession: (connection, id, proceed) =>
      db.terminateSession(connection, id, proceed: proceed),
);
```

Tanpanya, ia mencatat peringatan.

Embedded worker (`SERVER_EMBED_QUEUE`, `SERVER_EMBED_SCHEDULER`,
`withEmbeddedWorker`) juga melaporkan sesinya, sejak 1.37.0: server mengakhiri
sesi milik worker yang dibunuhnya saat berhenti, yang crash, atau yang berakhir
tanpa menutupnya, juga dengan satu isolate HTTP. `EmbeddedWorkers` yang Anda
buat sendiri menerima `terminateSession` yang sama; `stop()`-nya menunggu
pengakhiran itu selesai, melewati batas waktunya sampai 20 detik bila
database tidak menjawab. Koneksi yang dibuka worker seperti itu saat
aplikasinya dilepas di akhir baru diketahui setelah pelepasan itu selesai.

Semua ini berlaku untuk koneksi `DatabaseManager` milik aplikasi sendiri, yang
ada di balik `DB`. Worker yang membuat manager lain (`DatabaseManager(config)`,
`db.forConnection(...)`) tidak melaporkan apa pun tentangnya: sesinya tetap
terbuka sampai proses berakhir.

`DB_TERMINATE_ORPHANED_SESSIONS=false` mematikannya (default `true`).
Atur ini bila ada pooler di antara aplikasi dan database yang bisa
menyerahkan sesi server kepada klien lain di antara dua statement: ProxySQL,
MaxScale, atau PgBouncer dalam mode transaction atau statement. Id sesi
menunjuk sesi server, bukan klien aplikasi, jadi di belakang pooler seperti
itu id milik worker yang dibunuh bisa menunjuk sesi yang saat itu melayani
klien lain. PgBouncer dalam mode session menyimpan satu sesi server untuk
satu klien dan aman.

Server PostgreSQL bisa menolak salah satu dari dua statement yang mengenali
sebuah sesi (`set_config('application_name', ...)` dan pembacaan barisnya
sendiri di `pg_stat_activity`), misalnya untuk role yang tidak boleh
menjalankan `set_config`. Koneksinya tetap dipakai, dan satu baris di
standard error, sekali per SQLSTATE untuk sebuah nama koneksi di setiap
isolate (paling banyak lima), memberi tahu bahwa sesi itu tidak dikenal: tidak ada yang mengakhirinya setelah worker
crash atau dibunuh, karena tidak ada bukti sesi mana yang miliknya. Beri
role itu hak aksesnya, atau andalkan `DB_IDLE_TRANSACTION_TIMEOUT`.

## Mendengarkan query
<!-- sha256:aa7eeb0a59e3 -->

`DB.listen((QueryExecuted query) { ... })` dipanggil setelah setiap query
dari builder, ORM, SQL mentah, dan migrasi, dengan SQL, binding, durasi, dan
koneksinya, misalnya untuk mencatat query yang lambat:

```dart
DB.listen((query) {
  if (query.time > 100.milliseconds) {
    Log.warning('Slow query', {
      'sql': query.sql,
      'ms': query.time.inMilliseconds,
    });
  }
});
```

Tanpa listener, query tidak diukur waktunya dan tidak dilaporkan. Daftarkan
listener sekali saja, di `boot` sebuah service provider: setiap listener
berjalan untuk setiap query di isolate itu. `DB.listen`,
`DB.listenTransactions`, dan `DB.whenQueryingForLongerThan` mengembalikan
fungsi yang menghapus listener tersebut. Yang dilempar listener `DB.listen`
keluar dari query itu apa adanya, bukan sebagai `QueryException`, seperti di
Laravel, padahal database sudah selesai mengerjakannya: tangkap di dalam listener
apa pun yang tidak boleh menggagalkan `INSERT` yang sudah tertulis.

Saat semua koneksi di pool tetap sibuk selama `DB_CONNECT_TIMEOUT`, query
atau transaksi melempar `PoolExhaustedException` (sebuah `QueryException`)
di PostgreSQL, MySQL, dan MariaDB: pool terlalu kecil untuk bebannya, atau
transaksi memegang koneksinya terlalu lama, bukan query yang lambat. Request
yang tidak menangkapnya dijawab seperti [load
shedding](deployment.md#load-shedding), yaitu `503` dengan `Retry-After` dan
`{"message": "Service Unavailable"}` (dengan `APP_DEBUG=true`, halaman
error), dan log hanya mendapat paling banyak satu baris per detik, yang mencatat jumlah sisanya (`suppressed`). Klien yang
otomatis mengulang `503` bisa mengulang apa yang sudah dikerjakan request itu
sebelum query yang tidak mendapat koneksi, sama seperti setelah `5xx` lain:
kumpulkan penulisan seperti itu dalam satu transaksi, yang mengambil
koneksinya lebih dulu. Di job atau command, ini tetap error seperti yang
lain. Pekerjaan yang dibatalkan selagi menunggu (request yang melewati
timeout-nya dengan `HTTP_CANCEL_ON_TIMEOUT=enforce`, job yang melewati
timeout-nya sendiri) langsung keluar dari antrean dengan
`OperationCancelledException`, dan yang berikutnya maju.

Untuk anggaran waktu, bukan query lambat satu per satu,
`whenQueryingForLongerThan` dari Laravel menjumlahkan query setiap request,
job, atau command dan memanggil handler sekali saat totalnya melewati
ambang:

```dart
DB.whenQueryingForLongerThan(500.milliseconds, (query) {
  Log.warning('Request spent over 500 ms in queries', {
    'total_ms': DB.totalQueryDuration.inMilliseconds,
  });
});
```

`DB.withQueryCount` menjalankan callback dan mengembalikan hasilnya beserta
query yang dijalankannya, sehingga masalah N+1 berubah menjadi test yang
gagal:

<!-- include: packages/daravel/test/docs/database_examples_test.dart#query-count -->
```dart
final (users, count, queries) = await DB.withQueryCount(
  () => User.query().with_([User.rels.posts]).get(),
);
expect(count, 2); // users, then every post in one query
```
<!-- /include -->

`DB.listenTransactions` melihat transaksi dimulai dan berakhir. `poolWait` adalah
lama transaksi menunggu koneksi, yang membedakan pool yang terlalu kecil dari
database yang lambat, dan `depth` lebih dari 1 untuk savepoint.

```dart
DB.listenTransactions((event) {
  if (event is DbTransactionBeginning && event.depth == 1) {
    metrics.record(event.poolWait);
  }
});
```

Aplikasi juga mengirimnya sebagai event `TransactionBeginning`,
`TransactionCommitted`, dan `TransactionRolledBack`, untuk `Event.listen`. Listener
yang gagal tidak memengaruhi transaksi; error-nya dicatat di log sebagai
warning. Callback `DB.listenTransactions` berjalan langsung di tempat: yang
melempar error saat transaksi atau savepoint dimulai membuatnya di-rollback, dan
yang melempar error setelah commit membuat `DB.transaction` melempar error,
sementara barisnya sudah ter-commit.

Listener yang menulis ke database sebaiknya melakukannya setelah transaksi
terluar berakhir (`depth` 1). Event dengan `depth` lebih tinggi datang saat
transaksi di sekitarnya masih terbuka, dan transaksi itu tidak menunggu listener
async: jika `DB.transaction` milik listener masih terbuka saat body selesai,
body itu di-rollback, sama seperti
[transaksi bersarang lain yang dibiarkan terbuka](#query).

## Tanggal dalam query
<!-- sha256:7f1c864a3b83 -->

`whereDate`, `whereYear`, `whereMonth`, dan `whereDay` membandingkan bagian
dari kolom tanggal. Shortcut dari Laravel 11 membandingkan dengan waktu saat
ini, dibaca dari `Clock` (jadi `freezeTime()` berlaku), dan menerima kolom
atau list:

| Method | Kondisi |
| :-- | :-- |
| `wherePast` / `whereNowOrPast` | sebelum / pada atau sebelum sekarang |
| `whereFuture` / `whereNowOrFuture` | setelah / pada atau setelah sekarang |
| `whereToday` | tanggalnya hari ini |
| `whereBeforeToday` / `whereTodayOrBefore` | tanggalnya sebelum / paling lambat hari ini |
| `whereAfterToday` / `whereTodayOrAfter` | tanggalnya setelah / paling cepat hari ini |

Masing-masing punya bentuk `orWhere…`, di `DB.table(...)` dan di query
model.

`DateTime` yang di-bind ke query (di `where`, `insert`, `update`, atau SQL
mentah) dikirim dalam UTC, begitu juga setiap `DateTime` di dalam list untuk
array PostgreSQL. Di kolom `date` yang tersimpan adalah harinya dalam UTC: di
mesin sebelah timur UTC, `DateTime(2024, 1, 2)` menjadi 1 Januari, jadi tulis
sebuah hari sebagai `DateTime.utc(2024, 1, 2)`. Kolom teks PostgreSQL
menyimpan ISO 8601, `2024-07-01T17:30:00.000Z`.

Di SQLite dan MySQL sebuah `DateTime` ditulis seperti
`Grammar::getDateFormat()` dari Laravel menulisnya, `Y-m-d H:i:s` tanpa
pecahan detik, sama dengan yang disimpan oleh cast model dan timestamp: SQLite
membandingkan tanggal sebagai teks, sehingga satu format menjaga
`where('ends_at', '>=', now)` tetap benar. Daravel 1.26 dan sebelumnya
mem-bind ISO 8601 di SQLite (`2026-11-05T17:40:36.052371Z`), yang terurut
setelah nilai mana pun di hari yang sama. Nilai seperti itu tetap terbaca
sebagai tanggal; agar perbandingannya benar, tulis ulang sekali per kolom:

```sql
UPDATE attempts SET submitted_at = strftime('%Y-%m-%d %H:%M:%S', submitted_at)
WHERE submitted_at LIKE '____-__-__T%';
```

### Pecahan detik
<!-- sha256:96ac62fa78c8 -->

Kolom tanggal menyimpan detik bulat kecuali diminta, seperti di Laravel.
`precision:` pada `dateTime`, `timestamp`, dan `time`, serta pada
`timestamps`, menyimpan hingga enam digit pecahan detik. `softDeletes`
menerimanya setelah nama kolom, `softDeletes('deleted_at', 3)`, karena Dart
tidak punya parameter bernama setelah parameter posisi opsional.

```dart
await schema.create('jobs', (table) {
  table.id();
  table.timestamp('next_run_at', precision: 3).nullable();
  table.timestamps(precision: 3);
});
```

| Database | `precision: 3` | Dengan `useCurrent()` |
| --- | --- | --- |
| PostgreSQL | `TIMESTAMP(3) WITHOUT TIME ZONE`, `TIME(3) WITHOUT TIME ZONE` | `DEFAULT CURRENT_TIMESTAMP` |
| MySQL, MariaDB | `DATETIME(3)`, `TIMESTAMP(3)`, `TIME(3)` | `DEFAULT CURRENT_TIMESTAMP(3)`: default harus punya presisi kolomnya |
| SQLite | Diabaikan: `DATETIME` dan `TIME` menyimpan teks yang ditulis | `DEFAULT CURRENT_TIMESTAMP` |

Default-nya tetap `precision: 0`: `TIMESTAMP(0) WITHOUT TIME ZONE` di
PostgreSQL, `TIMESTAMP` di MySQL. `precision: null` memakai default
database itu sendiri, 6 digit di PostgreSQL dan 0 di MySQL. Presisi di luar
0 sampai 6 memberi `ArgumentError`.

Model menulis tanggalnya dalam detik bulat. `dateFormat` (`$dateFormat`
dari Laravel), sebuah format `date()` PHP, mengubahnya:

```dart
static final ModelDefinition<Job> definition = ModelDefinition<Job>(
  table: 'jobs',
  factory: Job.new,
  dateFormat: 'Y-m-d H:i:s.v', // .u untuk mikrodetik
  casts: {'next_run_at': Cast.dateTime},
);
```

- Berlaku untuk atribut yang di-cast dengan `Cast.dateTime`,
  `Cast.dateTimeFormat`, dan `Cast.dateTimeIn` (pada jam dinding zonanya),
  serta untuk timestamp yang ditulis model dan query-nya: save, `touch`,
  `increment`, `update` pada query, dan soft delete. Timestamp pivot
  `belongsToMany` tetap dalam detik bulat.
- Timestamp yang tidak di-cast model ditulis dalam format itu dan tetap
  `DateTime` di model, seperti tanpa `dateFormat`.
- Pembacaan sudah menerima pecahan apa pun.
- Tanpa `dateFormat` tidak ada yang berubah, jadi aplikasi Laravel yang
  berbagi database tetap membaca format yang ditulisnya.
- Driver mengikat `DateTime` dalam detik bulat di MySQL, MariaDB, dan
  SQLite, seperti di atas, dan utuh di PostgreSQL. Untuk menulis pecahan
  lewat query builder di ketiga database pertama, ikat teksnya:
  `formatPhpDate(value, 'Y-m-d H:i:s.v')`.

`Schema.getColumns` melaporkan presisinya di `type`: `datetime(3)` di MySQL
dan MariaDB. Di PostgreSQL, `type` kolom time atau timestamp adalah
`format_type` seperti yang dibaca Laravel, `timestamp(3) without time
zone`, padahal sebelum 1.30.0 isinya `timestamp without time zone`; tipe
lain tetap `data_type`. `dartisan db:table` menampilkannya, dan
`dartisan model:sync` memberi peringatan untuk kolom yang menyimpan
pecahan sementara `dateFormat` model tidak menulisnya (di PostgreSQL,
time atau timestamp tanpa presisi menyimpan 6 digit), dan untuk kolom
`time(p)`, yang tidak ditulis cast tanggal mana pun.

## Paginasi
<!-- sha256:4fc5aa2c8d56 -->

`paginate()`, `simplePaginate()`, dan `cursorPaginate()` membaca halaman
(atau cursor) dan path absolut dari request saat ini, seperti Laravel, dan
diserialisasi ke JSON Laravel yang persis sama: key yang sama dengan urutan
yang sama, `links` dengan jendela geser dan nomor `page` dari Laravel,
`current_page_url` untuk paginasi sederhana, dan cursor yang di-encode
seperti `Cursor::encode()` dari Laravel, sehingga cursor yang diterbitkan
salah satu framework bekerja di framework lainnya. Pakai
`withQueryString()` atau `appends({...})` untuk mempertahankan parameter
query tambahan.

`paginate()` menjalankan `COUNT(*)` untuk total hanya bila perlu. Halaman
pertama dibaca sebelum dihitung, dan halaman pertama yang tidak penuh
(termasuk yang kosong) sudah memuat semua baris, jadi hitungannya
dilewati. Halaman berikutnya tetap dihitung lebih dulu, begitu juga query
dengan `groupBy`, `having`, `distinct`, union, SQL mentah di pilihan kolom
atau urutannya, atau kunci baris. Laravel selalu menghitung lebih dulu;
JSON-nya sama. Test yang mengharapkan jumlah query yang persis
(`DB.withQueryCount`) melihat satu query lebih sedikit untuk halaman
pertama seperti itu.

Totalnya adalah jumlah baris yang dihasilkan query di semua halaman. Untuk
`groupBy` itu berarti jumlah grup, untuk `having` baris yang lolos, dan
untuk `distinct` atau union baris yang tersisa: semuanya dihitung sebagai
`SELECT COUNT(*) FROM (<query-nya>)`. MySQL dan MariaDB menolak subquery
seperti itu bila memilih dua kolom dengan nama yang sama (`posts.id` dan
`users.id`, atau, dengan `distinct()` atau union, `*` pada join): pilih kolomnya satu per satu, dengan alias
untuk salah satunya. SQL mentah yang mengubah jumlah
baris tidak terdeteksi, jadi tulis `distinct()`, bukan
`selectRaw('DISTINCT kind')`. Dengan `lockForUpdate()` atau `sharedLock()`,
PostgreSQL hanya mengunci baris di halaman itu; MySQL dan MariaDB mengunci
setiap baris yang dihitung, seperti di Laravel.

`count()` dan agregat lainnya membaca union, atau query dengan `having`,
dengan cara yang sama: `sum('total')` menjumlahkan kolom `total` dari
baris-barisnya, dan `limit`-nya berlaku. SQL mentah (`sum(DB.raw('n * 2'))`)
juga membaca baris-baris itu. Pada join tanpa `select()`, nama kolom,
`sum('item_id')` atau `sum(DB.raw('item_id'))`, boleh berasal dari tabel mana
pun, asalkan hanya ada di satu tabel; SQL mentah lainnya hanya menemukan kolom
dari tabel query itu sendiri, jadi pilih apa yang dijumlahkan.
`distinct().count()` adalah jumlah baris yang berbeda. Laravel mengabaikan `distinct()` di sana dan di total
`paginate()`. `limit()` atau `offset()` pada query lainnya tidak ikut dalam
agregat; Laravel mengirimnya, sehingga `offset(5).count()` adalah `0` di sana.
Setelah `groupBy()` saja, `count()` adalah hitungan grup
pertama, seperti di Laravel, tetapi tanpa `orderBy()` yang di Laravel tetap
ikut; jumlah grupnya adalah `(await query.get()).length`, atau total sebuah
halaman.

Untuk endpoint baca yang menyajikan kolom mentah, kembalikan
`DB.table('users').orderBy('id').paginateJson(columns: ['id', 'name'])`.
Respons JSON memuat data dan tautan yang sama dengan
`select(...).paginate()` untuk kolom tersebut. Metode ini mengganti pilihan
kolom pada salinan query dan mempertahankan filternya. Tentukan kolom yang
boleh dibaca di kode aplikasi. Jangan meneruskan daftar kolom dari request
secara langsung. Gunakan paginasi model bila respons bergantung pada
atribut tersembunyi, cast, atau `toJson()` khusus.

Sertakan minimal satu nama kolom biasa. Nama tabel boleh ditambahkan
sebagai awalan. Wildcard, alias, ekspresi, dan union ditolak. SQLite bisa
menulis nilai kolom ke JSON tanpa membuat map untuk setiap baris. Di dalam
transaksi, saat nama kolom hasil berulang, atau pada driver lain, Daravel
tetap memakai map seperti biasa, dengan byte yang sama: test di bawah
`refreshDatabase` berjalan di dalam transaksi, jadi membaca lewat map.

Key-key itu mengikuti `COMPAT_LARAVEL_VERSION`
([Koeksistensi dengan Laravel](laravel-coexistence.md#versi-laravel-yang-lebih-lama)),
seperti yang ditulis setiap versi mayor Laravel; `meta` pada resource ikut
mengikutinya:

| Key | Paginator | Ditulis mulai |
| :-- | :-- | :-- |
| `page` di setiap `links` | `paginate()` | Laravel 12 (12.23.0) |
| `current_page_url` | `simplePaginate()` | Laravel 12 (12.15.0) |
| `next_cursor`, `prev_cursor` | `cursorPaginate()` | Laravel 9 (9.1.0) |

`?page=` dibaca dari query string dengan aturan yang dipakai paginator
Laravel untuk inputnya: bilangan bulat yang ditulis dengan digit, tanpa nol
di depan, boleh dengan tanda dan spasi di sekelilingnya. Selain itu (`010`,
`0x10`, `1e2`), nilai yang tidak ada, dan bilangan di bawah 1 dibaca
sebagai halaman 1, dan halaman setelah halaman terakhir adalah halaman
kosong dengan metadata dari request. `page:` bernilai 0 yang Anda berikan
di kode membaca nilai dari request, dan `perPage:` dibaca paling kecil 1
dan paling besar `Pagination.maxPerPage`; `per_page` pada paginator adalah
ukuran yang dipakai. Pada aplikasi Laravel, middleware dapat mengubah nilai
itu sebelum paginator membacanya (middleware default melakukan trim), dan
halaman dapat berasal dari body; Daravel hanya membaca query string.

`cursorPaginate()` memerlukan setiap kolom urutan ada di baris hasil dengan
namanya sendiri; jika tidak, halaman yang berisi baris menjadi
`StateError`. Penelusuran lewat `next_cursor` mengunjungi semua baris hanya
jika gabungan kolom urutan unik dan tidak berisi `NULL` (`orderBy('id')`):
baris yang berisi `NULL` pada kolom urutan terlewat ketika database
mengurutkan `NULL` setelah nilai lain (descending pada SQLite, MySQL, dan
MariaDB, ascending pada PostgreSQL), dan penelusuran itu tetap berakhir.

`cursorPaginate()` dan `chunkById()` menambahkan batasnya (`id > ?`,
kondisi cursor) setelah kondisi query, dan lebih dulu memberi tanda kurung
pada kondisi tersebut bila digabung dengan `orWhere` (atau method `or*`
lain): `(a OR b) AND id > ?`, sehingga setiap halaman berlanjut setelah
halaman sebelumnya. Laravel 12 menambahkan batas itu setelah kondisinya apa
adanya, sehingga penelusuran dengan cursor dapat menerima halaman yang sama
terus-menerus; Laravel 13.50 juga memberi tanda kurung untuk
`cursorPaginate()`. `OR` yang ditulis di dalam SQL mentah (`whereRaw`) tidak
dapat dikenali: tulis di dalam tanda kurung, atau penelusuran dapat
mengulang halaman.

`chunkById()` membaca nilai untuk melanjutkan dari baris terakhir setiap
halaman. Query yang tidak memilih kolom itu, atau baris terakhir yang berisi
`NULL` di sana, menghasilkan `StateError` setelah callback menerima halaman
tersebut, juga bila itu satu-satunya halaman, seperti di Laravel: `The
chunkById operation was aborted because the [id] column is not present in the
query result.` Bila kolom itu bernama lain di baris hasil, sebutkan namanya:
`select(['posts.id as post_id'])` dengan
`chunkById(100, fn, column: 'posts.id', alias: 'post_id')`.

`chunk()`, `chunkById()`, dan `lazy()` mematuhi `limit()` dan `offset()` dari
query-nya, dihitung untuk semua halaman bersama-sama, dan menolak ukuran di
bawah 1. `offset()` pada `cursorPaginate()` hanya berlaku untuk halaman
pertama. Pada join, pilih kolom yang dipakai `cursorPaginate()` untuk
mengurutkan, dan beri alias pada kolom bernama sama dari tabel lain
(`authors.id as author_id`). Bila pilihan kolomnya menyebut kolom lain itu,
hasilnya `CursorOrderError`. Dengan `*` hanya database yang tahu milik siapa
kolomnya: halaman yang angkanya tidak bertambah maju ditolak, tetapi bila nilai
pengurut pertama yang berbeda berupa teks atau tanggal, klien masih dapat dibawa
berputar-putar.

`?cursor=` yang bukan cursor dari query tersebut dibaca sebagai tidak ada
cursor, sehingga hasilnya halaman pertama: cursor yang bukan base64 dari
objek JSON dengan `_pointsToNextItems`, cursor tanpa nilai untuk kolom yang
dipakai query untuk mengurutkan, dan cursor dengan list atau map sebagai
nilai tersebut. Cursor yang nilainya bertipe lain dari kolomnya
menghasilkan halaman pertama jika database menolak nilai itu (PostgreSQL;
ini memerlukan statement kedua dan dicatat di log sebagai warning), dan
halaman hasil perbandingan database itu sendiri jika database
membandingkan lintas tipe (SQLite, dan MySQL untuk sebagian besar tipe).

## Padanan Laravel
<!-- sha256:46fab5224d1b -->

Bagian lain dari Laravel yang ikut didukung, beserta API yang bisa dicari di pub.dev.

| Laravel | Daravel | API | Catatan |
| :-- | :-- | :-- | :-- |
| `DB::statement($sql)` | `await DB.statement(sql)` | `DB.statement` |  |
| `DB_URL=postgres://user:pass@host/db (ConfigurationUrlParser)` | `DB_URL, ConnectionConfig.withUrl(url)` | `ConnectionConfig.withUrl` | Digabung seperti Laravel 12: bagian URL menggantikan nilai DB_*, sisanya tetap. |
| `DB::transaction($fn, attempts: 5)` | `DB.transaction(fn, attempts: 5), with jitter between retries` | `DatabaseManager.retryDelay` |  |
| `->whereToday('starts_at') / wherePast / whereFuture / whereBeforeToday` | `.whereToday('starts_at') / wherePast / whereFuture / whereBeforeToday` | `QueryBuilder.whereToday` | Terhadap `Clock.now()`. |
| `whereNone(['a', 'b'], 'like', '%x%')` | `whereNone(['a', 'b'], 'like', '%x%')` | `QueryBuilder.whereNone` |  |
| `where('meta->lang', 'id') / update(['meta->lang' => 'en'])` | `where('meta->lang', 'id') / update({'meta->lang': 'en'})` | `QueryGrammar.jsonSelector` |  |
| `->insertGetId($values)` | `await DB.table(t).insertGetId(values)` | `QueryBuilder.insertGetId` |  |
| `->upsert($values, $uniqueBy)` | `.upsert(values, uniqueBy)` | `QueryBuilder.upsert` |  |
| `->chunkById(100, fn)` | `.chunkById(100, (rows) async {...})` | `QueryBuilder.chunkById` |  |
| `->selectSub($query, 'alias')` | `.selectSub(query, 'alias')` | `QueryBuilder.selectSub` |  |
| `->toSql() / toRawSql()` | `.toSql() / .toRawSql()` | `QueryBuilder.toRawSql` |  |
| `Schema::table / dropIfExists / hasTable / hasColumn` | `schema.table / dropIfExists / hasTable / hasColumn` | `SchemaBuilder.hasColumn` |  |
| `$table->id() / string() / foreignId()->constrained()` | `table.id() / string() / foreignId().constrained()` | `Blueprint.foreignId` |  |
| `$table->morphs('taggable') / nullableMorphs / uuidMorphs / ulidMorphs` | `table.morphs('taggable') / nullableMorphs / uuidMorphs / ulidMorphs` | `Blueprint.nullableMorphs` |  |
| `$table->timestamps() / softDeletes() / rememberToken()` | `table.timestamps() / softDeletes() / rememberToken()` | `Blueprint.softDeletes` |  |
