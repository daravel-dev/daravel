<!-- source: excel.md -->
<!-- sha256:6fbb8df25e91 -->
# Excel dan CSV

`daravel_excel` mengekspor dan mengimpor spreadsheet dengan concern dari
[Laravel Excel](https://docs.laravel-excel.com) 3.1 (`FromQuery`,
`WithHeadings`, `ToModel`, `WithValidation`, ...). Sheet ditulis sambil
dibaca: baris diambil dari database per chunk lalu langsung dikirim sebagai
XLSX terkompresi (atau CSV) ke client HTTP atau ke disk, sehingga ekspor
500.000 baris memakai memori yang sama dengan ekspor 10 baris.

```bash
dartisan pub:add excel
```

`pub:add` menambahkan dependency dan [command](#command)-nya; dengan
`dart pub add daravel_excel`, command ditambahkan sendiri. Tidak perlu
setup lain: `Excel` memakai database, storage, dan validasi aplikasi.

## Ekspor
<!-- sha256:6459a51e4e4d -->

Impor `package:daravel_excel/daravel_excel.dart`, lalu:

<!-- include: packages/daravel_excel/test/guide_examples_test.dart#excel-export -->
```dart
final class StudentsExport
    implements FromQuery, WithHeadings, WithMapping, WithColumnFormatting {
  StudentsExport(this.schoolId);
  final int schoolId;

  @override
  Object query() =>
      Student.where(Student.cols.schoolId.eq(schoolId))
          .with_([Student.rels.classroom])
          .orderBy(Student.cols.name);

  @override
  List<Object?> headings() => [
    'NISN',
    'Name',
    'Class',
    'Average',
    'Registered',
  ];

  @override
  List<Object?> map(Object? row) {
    final student = row as Student;
    return [
      student.nisn,
      student.name.toUpperCase(),
      student.classroom?.name ?? '-',
      student.averageScore,
      student.createdAt, // a DateTime becomes an Excel date
    ];
  }

  @override
  Map<String, String> columnFormats() => {'D': NumberFormat.number00};
}
```
<!-- /include -->

<!-- include: packages/daravel_excel/test/guide_examples_test.dart#excel-download -->
```dart
// routes/web.dart
void reportRoutes(Router router) {
  // A streamed download (the type follows the extension)
  router.get(
    '/reports/students.xlsx',
    (_) => Excel.download(StudentsExport(1), 'students-2026.xlsx'),
  );
}
```
<!-- /include -->

<!-- include: packages/daravel_excel/test/guide_examples_test.dart#excel-store -->
```dart
// A file on a disk, local or S3 (daravel_s3), streamed too
await Excel.store(StudentsExport(1), 'reports/students.xlsx', disk: 's3');

// Bytes or a stream
final bytes = await Excel.raw(StudentsExport(1), ExcelType.csv);
```
<!-- /include -->

| Concern | |
| :-- | :-- |
| `FromQuery` | `ModelQuery` (model, beserta eager load per chunk) atau `QueryBuilder` (map), dibaca 1.000 baris sekali jalan (`WithCustomChunkSize`) |
| `FromCollection` | list atau iterable apa pun |
| `FromGenerator` | sebuah `Stream`, dibaca sambil file ditulis |
| `WithHeadings` | baris pertama (list of list untuk beberapa baris heading) |
| `WithMapping` | mengubah baris sumber menjadi sel (list of list untuk beberapa baris) |
| `WithTitle` | nama sheet (dibuat valid: maksimal 31 karakter, tanpa `[]:*?/\`) |
| `WithMultipleSheets` | satu sheet per export di `sheets()` |
| `WithColumnFormatting` | format angka per kolom, `'D'` atau `'B:D'` (`NumberFormat`) |
| `WithColumnWidths` | lebar per kolom |
| `WithStyles` | gaya sel per baris, kolom, sel, atau rentang ([di bawah](#gaya-dan-sel-gabungan)) |
| `WithMergeCells` | rentang sel gabungan |
| `WithCustomCsvSettings` | delimiter, enclosure, akhir baris, byte order mark |

Tanpa `WithMapping`, model ditulis sebagai nilai JSON-nya, map sebagai
nilainya, dan list apa adanya. Di XLSX, angka, boolean, dan tanggal tetap
bertipe (`DateTime` tepat tengah malam diformat sebagai tanggal, selain itu
sebagai tanggal dan jam); teks ditulis inline, sehingga tidak ada tabel
shared strings yang membesar di memori. Karakter kontrol di dalam teks
ditulis seperti Excel menuliskannya (`_x0001_`) dan dibaca kembali sebagai
karakter itu; teks yang hanya mirip escape seperti itu tetap menjadi teks
(`_x005F_x0001_` di dalam berkas). NUL tidak ditulis. CSV membungkus setiap field dengan
tanda kutip, seperti writer PhpSpreadsheet, dan hanya berisi sheet
pertama.

Spreadsheet menjalankan sel CSV yang diawali `=`, `+`, `-`, atau `@`
sebagai formula, sehingga nama yang diketik sebagai `=HYPERLINK(...)`
menjadi link aktif saat staf membuka hasil ekspor. Untuk ekspor yang berisi
ketikan pengguna, kembalikan `CsvSettings(escapeFormulas: true)` dari
`getCsvSettings()`: sel teks seperti itu diberi awalan `'` dan tampil
sesuai ketikannya. Angka, tanggal, boolean, dan teks angka biasa (`-5`,
`+6281234567`) tidak diubah. Opsi ini mati secara default, seperti di
Laravel Excel, karena mengubah teks yang diterima pembaca. XLSX tidak
memerlukannya: sel teksnya tidak pernah menjadi formula.

Berbeda dengan Laravel Excel, tidak ada `ShouldAutoSize`: nilai terlebar
sebuah kolom baru diketahui setelah semua baris ditulis, padahal file
di-stream. Gunakan `WithColumnWidths`.

### Gaya dan sel gabungan
<!-- sha256:a106889ad74e -->

`WithStyles` memberi gaya pada sel XLSX, seperti `WithStyles` di Laravel
Excel: satu `CellStyle` per key memuat isi array gaya yang paling sering
dipakai (tebal, miring, garis bawah, ukuran, nama, dan warna font, isian
warna solid, border di keempat sisi, perataan, pembungkusan teks, format
angka). `WithMergeCells` menggabungkan rentang sel, di tempat Laravel Excel
memanggil `$sheet->mergeCells()`:

<!-- include: packages/daravel_excel/test/guide_examples_test.dart#excel-styles -->
```dart
final class ReportCardExport
    implements FromCollection, WithStyles, WithMergeCells, WithColumnWidths {
  @override
  List<Object?> collection() => [
    ['Report card, term 1'],
    ['Subject', 'Score', 'Grade'],
    ['Mathematics', 91, 'A'],
    ['Physics', 78, 'B'],
  ];

  @override
  Map<Object, CellStyle> styles() => {
    1: const CellStyle(
      bold: true,
      fontSize: 14,
      horizontal: HorizontalAlignment.center,
    ),
    2: const CellStyle(bold: true, fill: 'DDEBF7'),
    'A2:C4': const CellStyle(border: BorderStyle.thin),
    'B': const CellStyle(horizontal: HorizontalAlignment.right),
  };

  @override
  List<String> mergeCells() => ['A1:C1'];

  @override
  Map<String, double> columnWidths() => {'A': 24, 'B:C': 10};
}
```
<!-- /include -->

Key berupa baris (`1`, `'1:3'`), kolom (`'B'`, `'B:D'`), sel (`'B2'`), atau
rentang (`'A1:C3'`). Key diterapkan berurutan, dan properti key yang
belakangan mengalahkan key sebelumnya bila keduanya mengaturnya: di atas,
baris 2 tebal dan berisi warna, dan selnya juga mendapat border dari
rentang. Key baris memberi gaya pada baris itu dari kolom A sampai sel
terakhirnya, seperti Laravel Excel; key kolom juga memberi gaya pada sel
yang kelak ditambahkan ke kolom itu; key sel atau rentang juga memberi gaya
pada sel kosongnya. Format `WithColumnFormatting` sebuah kolom tetap
berlaku kecuali gaya mengatur `numberFormat`-nya sendiri, dan tanggal tetap
memakai format tanggal.

File di-stream, jadi hanya baris yang ditulis ekspor yang diberi gaya:
rentang di bawah baris terakhir tidak memberi gaya apa pun di sana. Rentang
gabungan tidak boleh tumpang tindih. Key, warna, atau rentang yang tidak
valid melempar error sebelum byte pertama ditulis. CSV mengabaikan gaya dan
sel gabungan.

## Impor
<!-- sha256:c360ee3f3b93 -->

<!-- include: packages/daravel_excel/test/guide_examples_test.dart#excel-import -->
```dart
final class StudentsImport
    with WithHeadingRow, SkipsEmptyRows
    implements ToModel, WithValidation, WithBatchInserts {
  StudentsImport(this.schoolId);
  final int schoolId;

  @override
  Model? model(Map<String, Object?> row) => Student.definition.newInstance({
    'school_id': schoolId,
    'nisn': '${row['nisn']}',
    'name': row['full_name'],
    'average_score': row['average'],
  });

  @override
  Map<String, Object> rules() => {
    'nisn': Rules.required().unique('students', 'nisn'),
    'full_name': Rules.required().string().max(150),
    'average': Rules.nullable().numeric().between(0, 100),
  };

  @override
  int get batchSize => 500;
}
```
<!-- /include -->

<!-- include: packages/daravel_excel/test/guide_examples_test.dart#excel-import-route -->
```dart
// routes/web.dart
void importRoutes(Router router) {
  router.post('/students/import', (request) async {
    final data = await request.validate({
      // mimes reads the content: xls for a .xls workbook, csv for most
      // comma CSVs, txt for others (semicolons, tabs, two columns, under
      // three lines). extensions reads the name.
      'spreadsheet': Rules.required()
          .file()
          .mimes(['xlsx', 'xls', 'csv', 'txt'])
          .extensions(['xlsx', 'xls', 'csv', 'tsv', 'txt']),
    });
    await Excel.import(StudentsImport(1), data.file('spreadsheet'));
    return {'message': 'Imported.'};
  });
}
```
<!-- /include -->

Route memvalidasi upload sebelum membacanya, seperti controller Laravel:
tanpa file, atau dengan file yang isi atau namanya berjenis lain,
jawabannya 422 pada `spreadsheet`. `mimes` membaca jenis file dari
isinya, seperti `finfo` PHP: CSV yang dipisah koma biasanya `csv`; CSV
yang dipisah titik koma atau tab, atau yang dua kolom atau kurang dari
tiga baris, adalah teks biasa (`txt`). Aturan lengkapnya ada di [Upload
file](validation.md#upload-file). Rule-nya mencantumkan `txt` di samping
`csv`, karena `mimes:xlsx,csv` saja menolak CSV seperti itu.
`extensions` membaca nama file dari client, sehingga teks bernama `.md`
juga ditolak. `mimes` memberi workbook `.xls` tipe `xls` dari isinya,
sehingga route ini menerimanya apa pun namanya (lihat [Format](#format)).
Teks bernama `.xls` atau `.xlsx` lolos kedua rule lalu gagal saat
dibaca, dengan `XlsFormatException` atau `ZipFormatException`.

`WithHeadingRow` memberi key pada setiap baris dari sel baris pertama,
di-slug dengan `_` (`Full Name` → `full_name`); heading kosong memakai
indeks kolomnya sebagai key. Tanpa concern ini, key baris adalah `'0'`,
`'1'`, .... Sumbernya bisa `UploadedFile`, path di disk
(`Excel.import(import, 'in/file.xlsx', disk: 's3')`), atau bytes.

Impor berjalan dalam satu transaksi database. Bila sebuah baris gagal
validasi, impor melempar `ExcelValidationException`, yaitu
`ValidationException` yang error-nya ber-key `<baris>.<atribut>` dengan
nomor baris di sheet, sehingga exception handler menjawab 422 bergaya
Laravel dan tidak ada data yang tersimpan:

```json
{
  "message": "The full name field is required. (and 1 more error)",
  "errors": {
    "3.full_name": ["The full name field is required."],
    "3.average": ["The average field must be between 0 and 100."]
  }
}
```

`e.failures` berisi daftar `Failure(row, attribute, errors, values)`,
seperti `failures()` di Laravel Excel. Dengan `SkipsOnFailure` (atau mixin
`SkipsFailures`, yang menyimpannya di `failures()`), baris yang gagal
dilewati dan baris lainnya tetap disimpan.

| Concern | |
| :-- | :-- |
| `ToModel` | baris menjadi model; model yang belum tersimpan akan disimpan, `null` melewati baris |
| `ToCollection` | semua baris sekaligus, atau per chunk dengan `WithChunkReading` |
| `OnEachRow` | setiap baris beserta nomor barisnya di sheet (`ExcelRow.index`) |
| `WithHeadingRow` | baris ber-key heading (`headingRow()` default 1) |
| `WithStartRow` / `WithLimit` | baris awal, jumlah baris |
| `WithValidation` | rule Daravel per baris (`'*.email'` juga diterima) |
| `WithCustomValidationMessages` / `WithCustomValidationAttributes` | pesan dan nama atribut |
| `WithChunkReading` | baris diproses per `chunkSize` |
| `WithBatchInserts` | satu `INSERT` per `batchSize` model (tanpa event model) |
| `SkipsEmptyRows` | lewati baris yang semua selnya kosong |
| `SkipsOnFailure` / `SkipsFailures` | lewati baris gagal alih-alih berhenti |
| `WithSheetSelection` / `WithMultipleSheetImports` | pilih sheet berdasarkan indeks atau nama, atau satu import per sheet |

Sel terbaca sebagai `int`, `double`, `bool`, atau `String`, sel kosong sebagai `null`. Sel tanggal
berupa nomor seri Excel, seperti yang dikembalikan Laravel Excel:
`ExcelDate.toDateTime` mengubah nomor itu menjadi `DateTime`. Workbook
yang disimpan dengan sistem tanggal 1904 (opsi Excel untuk Mac) menyimpan
nomor seri 1.462 hari lebih rendah. Di dalam import, `ExcelDate`
mengetahui sistem workbook yang sedang diimpor. Baris yang Anda pakai
setelah import, di job antrean, atau dari `Excel.toArray` tidak
menyebutkannya: ubah tanggalnya di dalam import, atau berikan
`date1904: await Excel.date1904(source)` ke `ExcelDate.toDateTime`. Export
menulis sistem 1900, jadi berikan `DateTime`-nya, bukan nomor dari baris
itu. Sel formula memberi nilai yang dihitung Excel saat file disimpan. Di CSV, `true` dan `false`
(huruf besar atau kecil) menjadi boolean dan teks berbentuk angka menjadi
angka kecuali diawali nol (`0123` tetap teks), seperti cara PhpSpreadsheet
membacanya, dan delimiter dideteksi di antara `,`, `;`, tab, dan `|`.

`Excel.toArray(source, headingRow: true)` mengembalikan baris dari semua
sheet.

Sebuah worksheet memuat paling banyak 16 384 kolom (`A` sampai `XFD`,
`maxColumns`), sesuai batas format dan Excel: sel di luar `XFD` membuat
pembacaan gagal dengan `FormatException`, bukan mengisi baris sampai ke
sana. Teks yang disimpan sekali untuk beberapa sel dibaca sampai 32 767
karakter, batas isi satu sel di Excel, seperti di Laravel.

### Format
<!-- sha256:76c387a1889f -->

| File | Dibaca sebagai | Dipilih dari |
| :-- | :-- | :-- |
| `.xlsx` (Excel 2007 ke atas) | workbook, semua sheet | nama file, atau `type: ExcelType.xlsx` |
| `.xls`, `.xlt` (Excel 97-2003, BIFF8) | workbook, semua worksheet | isi file, apa pun kata nama file atau `type:` |
| `.csv`, `.txt` | CSV | nama file, atau `type: ExcelType.csv` |
| `.tsv` | nilai yang dipisah tab | nama file, atau `type: ExcelType.tsv` |
| workbook Excel 5.0/95 (BIFF5) | tidak dibaca | |
| workbook dengan password untuk membuka | tidak dibaca | |
| file OLE2 lain (`.doc`, `.ppt`) | tidak dibaca | |

Jenis file mengikuti namanya (nama dari client untuk upload, path di
disk) kecuali `type:` menentukan lain; bytes memerlukan `type:`, dan
nama lain melempar `ArgumentError`. Sebelum melihat nama,
`Excel.import` dan `Excel.toArray` membaca byte pertama. File compound
OLE2, yaitu yang disimpan Excel 97-2003 sebagai `.xls` dan yang
disimpan Excel ketika workbook dienkripsi dengan password, dibaca
sebagai `.xls` bila direktorinya punya stream `Workbook`, apa pun kata
nama file atau `type:`. File OLE2 lain melempar
`UnsupportedSpreadsheetFormatException` sebelum ada baris yang dibaca
atau transaksi yang dibuka. `format`-nya `.xls (Excel 5.0/95, BIFF5)`
untuk stream `Book`, `a password-protected workbook` untuk stream
`EncryptionInfo` dan `EncryptedPackage`, dan `an OLE2 compound file
that is not an Excel workbook` selain itu. `.xls` yang dienkripsi
dengan password (record `FILEPASS`) melempar yang password saat
dibaca. File bernama `.xls` yang bukan file OLE2, atau yang rusak,
melempar `XlsFormatException`. `XlsxReader.open` melempar
`ZipFormatException` untuk `.xls`, yang dibaca oleh `XlsReader`.

`.xls` memberi nilai yang sama dengan `.xlsx`: bilangan bulat sebagai
`int`, bilangan lain sebagai `double`, tanggal sebagai nomor serinya
(lihat `ExcelDate`), boolean, teks, hasil formula yang tersimpan, dan
sel error sebagai teksnya (`#DIV/0!`). Worksheet tersembunyi ikut
dibaca; chart sheet, macro sheet, format, dan style tidak. Daravel
tidak menulis `.xls`: `Excel.download`, `Excel.store`, `Excel.raw`, dan
`Excel.stream` dengan `ExcelType.xls` melempar `UnsupportedError`.

Berbeda dengan `.xlsx`, `.xls` dibaca ke memori: stream `Workbook`-nya
utuh (paling banyak 256 MiB, `XlsReader.maxStreamBytes`), dan sel setiap
sheet sebelum baris pertamanya. Sheet BIFF8 berisi paling banyak 65.536
baris dengan 256 kolom, dan sel setelah kolom 256 menjadi
`XlsFormatException`. Begitu juga workbook yang mencantumkan lebih dari
1.024 sheet (`XlsReader.maxSheets`), atau yang sheet-sheetnya berisi
lebih dari 4.194.304 sel seluruhnya (`XlsReader.maxCells`, 32 MiB):
setiap baris dihitung sekali, ditambah selnya sampai sel terakhirnya,
termasuk sel kosong sebelumnya. Begitu juga tabel shared string yang
mencantumkan lebih banyak string dari itu (`XlsReader.maxSharedStrings`).

Laravel Excel membaca `.xls` dengan reader `Xls` dari PhpSpreadsheet,
termasuk file Excel 5.0/95; Daravel membacanya mulai Excel 97.
`message` dari exception ini menyebut format yang ditemukan, format
yang dibaca Daravel, dan apa yang harus dilakukan, untuk pengguna atau
log (pesannya dalam bahasa Inggris):

```text
Cannot read "posts.xls": it is .xls (Excel 5.0/95, BIFF5), which Daravel does not read. Daravel reads .xlsx (Excel 2007 and later), .xls (Excel 97-2003), .csv and .tsv (.txt is read as CSV). Open it in Excel and save it as .xlsx (Excel Workbook).
```

Workbook yang dilindungi password menyebut `it is a password-protected
workbook` dan meminta password dihapus sebelum disimpan sebagai
`.xlsx`. `e.format` dan `e.fileName` memuat bagian-bagiannya.

Untuk menjawab 422, validasi seperti route di atas:

- `mimes(['xlsx', 'xls', 'csv', 'txt'])` membaca isi file. File OLE2
  yang punya stream `Workbook` atau `Book` bertipe `xls` apa pun namanya,
  termasuk yang diganti namanya menjadi `.xlsx` (lihat [Upload
  file](validation.md#upload-file)), sehingga `mimes:xlsx,xls` yang
  di-port dari Laravel menerima workbook `.xls`, seperti di Laravel.
  `.xlsx` yang dilindungi password, `.doc`, dan `.ppt` ditolak; workbook
  Excel 5.0/95, atau `.xls` yang berpassword, bertipe `xls` dan sampai ke
  exception di atas.
- `extensions(['xlsx', 'xls', 'csv', 'tsv', 'txt'])` membaca nama file
  dari client, dan menolak teks yang lolos `mimes` sebagai `txt` bila
  namanya menyebut jenis lain, misalnya `.md`. Teks bernama `.xls` lolos
  kedua rule lalu melempar `XlsFormatException` saat dibaca.

Aplikasi yang lebih suka pesan exception dapat menangkapnya, lalu
melempar
`ValidationException.withMessages({'spreadsheet': [e.message]})`.

## Command
<!-- sha256:878deb1f246e -->

```dart
// bootstrap/commands.dart
import 'package:daravel_excel/commands.dart';

final List<CommandFactory> commands = [...excelCommands];
```

```bash
dartisan make:export StudentsExport --model=Student   # lib/app/exports/
dartisan make:import StudentsImport --model=Student   # lib/app/imports/
```

## Queue
<!-- sha256:51a6d44a1174 -->

Export adalah class di aplikasi Anda, jadi ekspor lewat queue adalah job
Anda sendiri yang memanggil `Excel.store` (didaftarkan di
`bootstrap/jobs.dart` seperti job lainnya):

<!-- include: packages/daravel_excel/test/guide_examples_test.dart#excel-job -->
```dart
final class ExportStudents extends Job {
  const ExportStudents(this.schoolId);
  final int schoolId;

  factory ExportStudents.fromJson(Map<String, Object?> json) =>
      ExportStudents(json['school_id'] as int);

  @override
  String get jobName => 'export-students';

  @override
  Map<String, Object?> toJson() => {'school_id': schoolId};

  @override
  Duration get timeout => 30.minutes;

  @override
  Future<void> handle(JobContext ctx) => Excel.store(
    StudentsExport(schoolId),
    'reports/$schoolId.xlsx',
    disk: 's3',
  );
}
```
<!-- /include -->

## Memori
<!-- sha256:3587b945b65d -->

`bench/bin/excel_memory.dart` menulis sepuluh kolom bertipe campuran (build
AOT, Windows 11, Dart 3.13.4):

| Baris | Tipe | File | Waktu | Puncak memori |
| --: | :-- | --: | --: | --: |
| 10.000 | XLSX | 0,5 MB | 0,2 s | 24 MB |
| 100.000 | XLSX | 5,0 MB | 1,9 s | 24 MB |
| 500.000 | XLSX | 25,1 MB | 9,9 s | 24 MB |
| 500.000 | CSV | 82,4 MB | 2,4 s | 24 MB |

Angka memori adalah puncak seluruh proses, termasuk runtime; nilainya
tidak bertambah seiring jumlah baris. Pembacaan juga men-stream sheet
dengan cara yang sama; shared strings sebuah XLSX (teks yang disimpan Excel
sekali per workbook) disimpan di memori selama workbook dibaca. XML-nya paling
banyak 256 MiB (`XlsxReader.maxPartBytes`), begitu juga XML satu baris sheet;
lebih dari itu menjadi `ZipFormatException`. Ukuran sheet sendiri tidak dibatasi.
Satu baris CSV paling banyak 268.435.456 karakter; lebih dari itu, misalnya
karena tanda kutip yang tidak pernah ditutup, menjadi `FormatException`. `.xls`
tidak di-stream: lihat [Format](#format).

## File Laravel Excel
<!-- sha256:0f54ee3acf03 -->

`bench/interop/excel.sh` menjalankan Laravel 12 dengan maatwebsite/excel
3.1 dan Daravel: masing-masing membaca file XLSX dan CSV yang ditulis pihak
lain, lengkap dengan teks, angka, boolean, sel kosong, dan tanggal.

## Padanan Laravel
<!-- sha256:ba32e933b82a -->

Bagian lain dari Laravel yang ikut didukung, beserta API yang bisa dicari di pub.dev.

| Laravel | Daravel | API | Catatan |
| :-- | :-- | :-- | :-- |
| `php artisan make:export UsersExport --model=User` | `dartisan make:export UsersExport --model=User` | `MakeExportCommand` |  |
