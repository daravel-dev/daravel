<!-- source: helpers.md -->
<!-- sha256:386f1b6599be -->
# String, helper, dan koleksi

Utilitas sehari-hari Laravel, dengan nama dan semantik yang sama sejauh
Dart memungkinkan:

<!-- include: packages/daravel/test/docs/guide_examples_test.dart#support -->
```dart
Str.slug('Laravel & Dart: Hello!'); // laravel-dart-hello
Str.snake('emailVerifiedAt'); // email_verified_at
Str.plural('category'); // categories
Str.limit('The quick brown fox', 9); // The quick...
Str.mask('ana@example.com', '*', 3); // ana************

final rows = [
  {'id': 1, 'role': 'admin', 'total': 10},
  {'id': 2, 'role': 'editor', 'total': 5},
  {'id': 3, 'role': 'admin', 'total': 7},
];
rows.pluck('id'); // [1, 2, 3]
rows.groupBy((row) => row['role']); // {admin: [...], editor: [...]}
rows.sumBy((row) => row['total'] as int); // 22
rows.sortByDesc((row) => row['total'] as int).pluck('id'); // [1, 3, 2]

final rate = await retry(3, fetchRate);
final cached = await rescue(() => fetchRate(0), fallback: 1.0);
blank('  '); // true
dataGet({
  'user': {'name': 'Ana'},
}, 'user.name'); // Ana
```
<!-- /include -->

## `Str`
<!-- sha256:95db8020e732 -->

| Kelompok | Method |
| :-- | :-- |
| Case | `snake`, `kebab`, `camel`, `studly`, `title`, `headline`, `ucfirst`, `lcfirst`, `ucwords` |
| URL | `slug` (huruf Latin beraksen menjadi ASCII, `@` menjadi `at`), `ascii` |
| Memotong | `after`, `afterLast`, `before`, `beforeLast`, `between`, `limit`, `words`, `mask`, `squish`, `start`, `finish`, `replaceFirst`, `replaceLast`, `padBoth`, `padLeft`, `padRight`, `trimChars` |
| Predikat | `contains`, `containsAll`, `startsWith`, `endsWith` (sebuah string atau list needle), `isUuid`, `isUlid`, `isJson`, `isAscii`, `wordCount` |
| Generator | `random` (aman secara kriptografis), `uuid` (v4), `ulid` |
| Infleksi | `plural(word, [count])`, `singular`, `pluralStudly`: aturan bahasa Inggris, bentuk tak beraturan dan kata tak terhitung yang umum; huruf besar-kecil input dipertahankan |

Helper yang sama bisa dirangkai langsung pada string, seperti `Str::of()`
dari Laravel:

```dart
final slug = rawTitle.after(':').squish().slug();
final model = 'blog_posts'.singular().studly(); // BlogPost
final masked = email.mask('*', 3);
abortIf(request.header('x-tenant').isBlank, 400); // juga untuk null
```

Method yang sudah dimiliki `String` (`contains`, `startsWith`, `padLeft`, …)
tetap bermakna seperti di Dart; `Str.contains` dan kawan-kawan memberi makna
Laravel. `replaceLast` dan `padBoth` hanya ada di `Str`. `isBlank`, `isFilled`, `orEmpty`, dan `nullIfBlank` bekerja pada
`String?`.

## Waktu
<!-- sha256:0550d1edf9b4 -->

```dart
await Cache.remember('leaderboard', 10.minutes, Leaderboard.compute);
final expires = 7.days.fromNow; // Clock.now() + 7 hari
post.createdAt.diffForHumans(); // 5 minutes ago
post.createdAt.diffForHumans(locale: 'id'); // 5 menit yang lalu
```

- `500.milliseconds`, `5.seconds`, `10.minutes`, `2.hours`, `7.days`,
  `2.weeks` adalah durasi; `.fromNow` dan `.ago` mengubahnya menjadi
  tanggal. Semuanya getter, bukan konstanta: di tempat Dart memerlukan
  konstanta (nilai default parameter, constructor atau koleksi `const`,
  anotasi), tulis `const Duration(seconds: 5)`.
- Pada `DateTime`: `isPast`, `isFuture`, `isToday`, `startOfDay`,
  `endOfDay`, dan `diffForHumans({other, locale})`.
- Perhitungan kalender seperti Carbon: `addMonths`/`subMonths` dan
  `addYears`/`subYears` meluap (31 Jan ditambah satu bulan menjadi 3 Mar),
  bentuk `…NoOverflow` tetap di bulan tujuan (28 Feb); `startOfWeek` (Senin)
  / `endOfWeek`, `startOfMonth` / `endOfMonth`, `startOfYear` / `endOfYear`
  (berakhir di `.999999`), `daysInMonth`, `isWeekend`, `isWeekday`,
  `isSameDay`, `isSameMonth`, `isSameYear`, dan
  `isBetween(start, end, inclusive:)`.
- Semua itu tetap di zona tanggalnya sendiri, seperti Carbon:
  `Clock.nowIn('Asia/Jakarta').startOfDay` adalah tengah malam di Jakarta,
  apa pun zona server, dan laporan "hari ini" di sana berjalan dari situ
  sampai `endOfDay`. Waktu yang dilompati jam ikut maju: pada hari yang
  dimulai pukul 01:00, `startOfDay` adalah 01:00.
- Semuanya membaca `Clock`, jadi `freezeTime()` dan `travel()` berlaku.
- `isToday` sama dengan dari Carbon: sebuah tanggal adalah hari ini bila
  harinya adalah hari ini di zonanya sendiri, jadi tanggal UTC dibandingkan
  dengan hari ini di UTC, waktu `Clock.nowIn(zone)` dengan hari ini di zona
  itu, dan tanggal lokal dengan hari ini di zona proses; `diffForHumans`
  membaca waktu sekarang (atau `other:`) di zona tanggal itu dengan cara
  yang sama. `today()` adalah tengah malam tanggal lokal proses. Jam yang dibekukan dihitung dari
  instannya, apa pun zona tempat ia dibekukan: setelah
  `Clock.travelTo(Clock.nowIn('Asia/Tokyo'))`, `today()` sama dengan
  setelah `Clock.travelTo` instan yang sama dalam UTC.
- `diffForHumans` sama dengan dari Carbon: satuan kalender utuh terbesar
  (`4 weeks ago`, lalu `1 month ago` dari tanggal yang sama di bulan
  sebelumnya), `from now` untuk masa depan, `before`/`after` dengan
  `other:`, dalam bahasa Inggris atau Indonesia (`yang lalu`,
  `dari sekarang`).

## `Number`
<!-- sha256:dadfc1465a3d -->

`Number` dari Laravel, dengan output yang sama seperti format intl Laravel
untuk locale `en` dan `id` (`Number.useLocale('id')` menetapkan default
untuk seluruh isolate, termasuk setiap request: panggil saat boot, dan
berikan `locale:` untuk satu pemanggilan; `fileSize`, `abbreviate`, dan
`forHumans` tidak menerimanya, seperti di Laravel):

| Pemanggilan | Hasil |
| :-- | :-- |
| `Number.format(1234567.891, precision: 2)` | `1,234,567.89` (`1.234.567,89` di `id`) |
| `Number.percentage(66.666, precision: 1)` | `66.7%` |
| `Number.currency(150000, code: 'IDR', locale: 'id')` | `Rp 150.000,00` |
| `Number.currency(150000, code: 'IDR')` | `IDR 150,000.00` |
| `Number.fileSize(5 * 1024 * 1024)` | `5 MB` |
| `Number.abbreviate(1230000, precision: 2)` | `1.23M` |
| `Number.forHumans(1500)` | `2 thousand` |
| `Number.ordinal(22)` | `22nd` (`ke-22` di `id`) |

Pembulatannya half to even, seperti ICU (`Number.format(2.5, precision: 0)`
menghasilkan `2`). Shortcut: `5242880.toFileSize()`, `1500.abbreviate()`,
`150000.toCurrency(code: 'IDR')`, `22.ordinal()`.

## `DaravelUri`
<!-- sha256:46c842a0a721 -->

`Uri` fluent Laravel, dengan nama lain karena `Uri` sudah dipakai `dart:core`. Setiap method
mengembalikan objek baru, dan query dibaca serta ditulis seperti di PHP.

```dart
final url = DaravelUri.of('https://shop.test/orders?page=1')
    .withQuery({'status': 'open'})
    .withoutQuery('page')
    .withFragment('top');

return url.redirect();
```

Key dengan titik menunjuk nilai di dalam nilai lain, pada keduanya:
`withoutQuery('filter.status')` mengeluarkan `status` dari
`filter[status]=open&filter[by]=me` dan membiarkan `by`.

## Proses
<!-- sha256:fc0bc7829bcf -->

`package:daravel/process.dart` menjalankan program lain. Library ini terpisah,
karena `Process` di dalamnya akan bentrok dengan `Process` dari `dart:io` di file
yang memakai keduanya.

```dart
import 'package:daravel/process.dart';

final result = await Process.run(['git', 'status']);
if (result.successful) Log.info(result.output);

final count = await Process.pipe([
  ['git', 'log', '--oneline'],
  ['wc', '-l'],
]);
final results = await Process.pool(commands, concurrency: 4);
```

- `timeout` (60 detik; `null` untuk tanpa batas) berlaku untuk seluruh
  perintah: menulis `input`-nya, menjalankannya, dan membaca output-nya.
  Perintah yang masih berjalan saat itu dimatikan dan
  `ProcessTimedOutException` dilempar. `pipe`
  dan `pool` menghitungnya untuk setiap perintah.
- Output berupa teks. Byte yang bukan UTF-8 menjadi `�` (U+FFFD); di antara
  perintah-perintah sebuah `pipe`, byte diteruskan apa adanya. Untuk output
  biner, biarkan perintah menulis file, atau pakai `dart:io`.
- Error yang dilempar `onOutput` mengakhiri perintah, dan menjadi error dari
  pemanggilan itu.
- Proses yang ditinggalkan perintah di latar belakang tidak menahan
  pemanggilan: satu detik setelah perintah selesai dan output-nya diam, atau
  pada `timeout` bila output itu tidak pernah diam, output ditutup. Arahkan output proses seperti itu ke file.

`Process.fake` mengganti perintah di dalam body-nya, jadi test tidak menjalankan
apa pun.

## Helper global
<!-- sha256:da6a1b8ecb1a -->

| Helper | Catatan |
| :-- | :-- |
| `abort`, `abortIf`, `abortUnless` | melempar `HttpException`; tanpa pesan, pesan JSON-nya kosong, seperti di Laravel |
| `retry(times, (attempt) async {...}, delay:, backoff:, when:)` | mencoba ulang sampai berhasil, melempar ulang error terakhir |
| `rescue(() async {...}, fallback:, report:)` | mengembalikan `fallback` saat error dan mencatatnya ke log kecuali `report: false` |
| `once(key, () => ...)` | di-memoize per scope request, job, atau command; Dart butuh key eksplisit |
| `blank`, `filled` | `null`, string yang hanya berisi spasi, dan koleksi kosong dianggap blank; `0` dan `false` tidak |
| `tap`, `value`, `dataGet(target, 'a.b.0', fallback)` | `dataGet` membaca map, list, dan model |
| `now()`, `today()` | membaca `Clock`, jadi `freezeTime()` dan `travel()` berlaku |
| `env(key, [fallback])` | environment yang sudah dimuat |

`app()` dari Laravel adalah `App.make<T>()`: `app` global akan tertutup oleh
variabel `app` yang dipakai di mana-mana dalam kode dan test Daravel.
`route()` adalah `router.url(name, params: {...})`, yang memberi path saja
kecuali Anda menambahkan `absolute: true`. `config()`
adalah `Config.get<T>(key)` dan `__()` adalah `trans(key)`. Tidak ada
`collect()`: [method koleksi](#koleksi) bekerja langsung pada setiap
`Iterable`. Tidak ada `Arr` juga: `dataGet` mencakup `Arr::get` dan
`data_get`. `dd()` dan `dump()` tidak disediakan.

## Koleksi
<!-- sha256:c27493cf0b7c -->

Helper koleksi adalah extension pada `Iterable` apa pun (list, set, hasil
query, koleksi model), jadi tidak ada yang perlu dikonversi: `pluck` (path
bertitik), `keyBy`, `groupBy`, `chunk`, `unique([by])`, `sumBy`, `avgBy`,
`sortBy`, `sortByDesc` (stabil), dan `partition`. Pada koleksi model, `pluck`,
`keyBy`, dan `groupBy` menerima nama atribut. Semuanya melengkapi
`package:collection` (`firstWhereOrNull`, `slices`, ...), bukan
menggantikannya.

## Perbedaan Daravel dari Laravel
<!-- sha256:7e4d80621a47 -->

Dibandingkan dengan Laravel 12.75.0; semua ini disengaja, atau batas yang
diketahui:

- **Huruf:** perubahan huruf besar dan kecil memberi satu huruf untuk satu
  huruf (`ß` tetap `ß`, Laravel menulis `SS`; `Σ` di akhir kata menjadi `σ`),
  dan `Str.camel`, `Str.studly`, serta `Str.lcfirst` mengubah huruf pertama
  dari aksara apa pun. `Str.ascii` dan `Str.slug` hanya mengenal huruf beraksen
  Eropa Barat (Latin-1 dan `œ`): `ł`, `ž`, atau `ẵ` tetap di `ascii` dan hilang dari `slug`, dan teks Yunani
  atau Kiril memberi slug kosong.
- **Kata:** `Str.wordCount` menghitung kata dari setiap aksara, dan
  `Str.words` dengan jumlah di bawah 1 tidak menyisakan apa pun.
  `Str.headline` mempertahankan kata `0`.
- **Jamak:** `Str.plural` membiarkan kata yang tidak berakhir dengan huruf `a`
  sampai `z` (`café`, `row2`), dan `Str.singular` hanya mengubah yang dikenal
  sebagai bentuk jamak.
- **Lebar:** `Str.limit` menghitung karakter; Laravel menghitung karakter
  lebar (CJK) dua kali. `padLeft` dengan pengisi kosong mengembalikan
  teksnya, sedangkan PHP melempar error.
- **Tanda:** `Str.squish` mempertahankan spasi berlebar nol, dan byte order
  mark (U+FEFF) dianggap spasi di `Str.snake`, `Str.camel`, dan sejenisnya.
  `Str.isAscii` menerima karakter kontrol.
- **Koleksi:** `unique` membandingkan seperti Dart, jadi `'1'` dan `1` adalah
  dua nilai; `groupBy` dan `keyBy` memisahkan `null` dan `''`; rata-rata
  selalu `double`.
- **`dataGet(target, '')`** memberi target itu sendiri: path kosong tidak
  menunjuk apa pun di bawahnya, juga di `pluck('')`. Laravel mencari key `''`,
  dan memakai `null` untuk target itu sendiri.
- **`DaravelUri`:** `+` di query adalah spasi, seperti di form; karakter yang
  tidak boleh ada di URI di-escape, sedangkan Laravel melempar error; dan
  `decode()` membiarkan path apa adanya serta mempertahankan fragment.

## Padanan Laravel
<!-- sha256:723a61840baa -->

Bagian lain dari Laravel yang ikut didukung, beserta API yang bisa dicari di pub.dev.

| Laravel | Daravel | API | Catatan |
| :-- | :-- | :-- | :-- |
| `now('Asia/Makassar')` | `Clock.nowIn('Asia/Makassar')` | `Clock.nowIn` |  |
| `Str::slug / snake / camel / studly / kebab / title / headline` | `Str.slug / snake / camel / studly / kebab / title / headline` | `Str.headline` |  |
| `Str::plural / singular / pluralStudly` | `Str.plural / singular / pluralStudly` | `Str.pluralStudly` | Aturan bahasa Inggris beserta bentuk tak beraturan yang umum. |
| `Str::random / uuid / ulid / isUuid / isJson` | `Str.random / uuid / ulid / isUuid / isJson` | `Str.ulid` |  |
| `Str::of($title)->after(':')->squish()->slug()` | `title.after(':').squish().slug()` | `DaravelString` | Method Str bisa dirangkai langsung pada string. |
| `now()->addMinutes(10) / Carbon::now()->subDays(7)` | `10.minutes.fromNow / 7.days.ago` | `DaravelDuration` |  |
| `$date->diffForHumans() / isPast() / isToday() / startOfDay()` | `date.diffForHumans() / isPast / isToday / startOfDay` | `DaravelDateTime` | Satuan dan kalimat Carbon, dalam bahasa Inggris dan Indonesia. |
| `->sum / avg / sortBy / sortByDesc / partition` | `.sumBy / avgBy / sortBy / sortByDesc / partition` | `DaravelIterable.partition` |  |
