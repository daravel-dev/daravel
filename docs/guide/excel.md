# Excel and CSV

`daravel_excel` exports and imports spreadsheets with the concerns of
[Laravel Excel](https://docs.laravel-excel.com) 3.1 (`FromQuery`,
`WithHeadings`, `ToModel`, `WithValidation`, ...). A sheet is written as it
is read: rows come from the database a chunk at a time and leave as
deflated XLSX (or CSV) straight to the HTTP client or a disk, so an export
of 500 000 rows uses the memory of an export of 10.

```bash
dartisan pub:add excel
```

`pub:add` adds the dependency and the [commands](#commands); with
`dart pub add daravel_excel` you add the commands yourself. No other setup
is needed: `Excel` uses the application's database, storage and
validation.

## Exports

Import `package:daravel_excel/daravel_excel.dart`, then:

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
| `FromQuery` | a `ModelQuery` (models, with their eager loads per chunk) or a `QueryBuilder` (maps), read 1 000 rows at a time (`WithCustomChunkSize`) |
| `FromCollection` | a list or any iterable |
| `FromGenerator` | a `Stream`, consumed as the file is written |
| `WithHeadings` | the first row (a list of lists for several) |
| `WithMapping` | a source row to its cells (a list of lists for several rows) |
| `WithTitle` | the sheet's name (made valid: 31 characters, no `[]:*?/\`) |
| `WithMultipleSheets` | one sheet per export in `sheets()` |
| `WithColumnFormatting` | number formats by column, `'D'` or `'B:D'` (`NumberFormat`) |
| `WithColumnWidths` | widths by column |
| `WithStyles` | cell styles by row, column, cell or range ([below](#styles-and-merged-cells)) |
| `WithMergeCells` | merged ranges |
| `WithCustomCsvSettings` | delimiter, enclosure, line ending, byte order mark |

Without `WithMapping`, a model is written as its JSON values, a map as its
values, a list as it is. Numbers, booleans and dates keep their type in
XLSX (a `DateTime` at midnight is formatted as a date, otherwise as date
and time); text is written inline, so no shared-strings table grows in
memory. A control character in a text is written as Excel escapes it
(`_x0001_`) and read back as that character; a text that only looks like
such an escape stays that text (`_x005F_x0001_` in the file). A NUL is left
out. A CSV encloses every field, as PhpSpreadsheet's writer does, and
holds the first sheet.

A spreadsheet runs a CSV cell that starts with `=`, `+`, `-` or `@` as a
formula, so a name typed as `=HYPERLINK(...)` becomes a live link when
staff open the export. For exports that hold what users typed, return
`CsvSettings(escapeFormulas: true)` from `getCsvSettings()`: such text
cells get a leading `'` and are shown as typed. Numbers, dates, booleans
and plain numeric text (`-5`, `+6281234567`) are left alone. It is off by
default, as in Laravel Excel, because it changes the text a reader gets
back. XLSX needs none of this: its text cells are never formulas.

Unlike Laravel Excel there is no `ShouldAutoSize`: a column's widest
value is only known once every row is written, and the file is streamed.
Use `WithColumnWidths`.

### Styles and merged cells

`WithStyles` styles XLSX cells, as Laravel Excel's `WithStyles`: a
`CellStyle` per key takes what its style arrays hold most often (bold,
italic, underline, font size, name and colour, a solid fill, a border on
all sides, alignment, wrapping, a number format). `WithMergeCells` merges
ranges, where Laravel Excel calls `$sheet->mergeCells()`:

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

A key is a row (`1`, `'1:3'`), a column (`'B'`, `'B:D'`), a cell (`'B2'`)
or a range (`'A1:C3'`). Keys apply in order, and a later key's properties
win over an earlier one's where both set them: above, row 2 is bold and
filled, and its cells also get the range's border. A row key styles that
row from column A to its last cell, as Laravel Excel does; a column key
also styles cells added to the column later; a cell or range key styles
its empty cells too. A column's `WithColumnFormatting` format stays unless
the style sets its own `numberFormat`, and a date keeps its date format.

The file is streamed, so only the rows the export writes are styled: a
range below the last row styles nothing there. Merged ranges may not
overlap. A key, colour or range that is not valid throws before the first
byte is written. CSV ignores styles and merges.

## Imports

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

The route validates the upload before reading it, as a Laravel
controller would: without a file, or with a file whose content or name
is of another type, the answer is a 422 on `spreadsheet`. `mimes` reads
the type from the content, as PHP's `finfo` does: a CSV split by commas
is usually `csv`; one split by semicolons or tabs, or of two columns or
of fewer than three lines, is plain text (`txt`). The exact rule is
under [File uploads](validation.md#file-uploads). The rule lists `txt`
beside `csv`, since `mimes:xlsx,csv` alone refuses such a CSV.
`extensions` reads the client's file name, so text named `.md` is
refused too. `mimes` types a `.xls` workbook `xls` by its content, so the
route takes one whatever it is called (see [Formats](#formats)). Text
named `.xls` or `.xlsx` passes both rules and then fails when read, with
an `XlsFormatException` or a `ZipFormatException`.

`WithHeadingRow` keys each row by the first row's cells, slugged with `_`
(`Full Name` → `full_name`); an empty heading is keyed by its column index.
Without it rows are keyed `'0'`, `'1'`, .... The source is an
`UploadedFile`, a path on a disk (`Excel.import(import, 'in/file.xlsx',
disk: 's3')`) or bytes.

The import runs in one database transaction. When a row fails validation
it throws `ExcelValidationException`, a `ValidationException` whose errors
are keyed `<row>.<attribute>` with the row's number in the sheet, so the
exception handler answers a Laravel-style 422 and nothing is saved:

```json
{
  "message": "The full name field is required. (and 1 more error)",
  "errors": {
    "3.full_name": ["The full name field is required."],
    "3.average": ["The average field must be between 0 and 100."]
  }
}
```

`e.failures` lists `Failure(row, attribute, errors, values)`, as Laravel
Excel's `failures()`. With `SkipsOnFailure` (or the `SkipsFailures` mixin,
which keeps them in `failures()`) failing rows are skipped and the others
saved.

| Concern | |
| :-- | :-- |
| `ToModel` | a row to a model; an unsaved one is saved, `null` skips the row |
| `ToCollection` | all rows at once, or a chunk at a time with `WithChunkReading` |
| `OnEachRow` | each row with its sheet row number (`ExcelRow.index`) |
| `WithHeadingRow` | rows keyed by headings (`headingRow()` is 1 by default) |
| `WithStartRow` / `WithLimit` | where to start, how many rows |
| `WithValidation` | Daravel's rules per row (`'*.email'` is accepted too) |
| `WithCustomValidationMessages` / `WithCustomValidationAttributes` | messages and attribute names |
| `WithChunkReading` | rows handled `chunkSize` at a time |
| `WithBatchInserts` | one `INSERT` per `batchSize` models (no model events) |
| `SkipsEmptyRows` | rows whose cells are all empty |
| `SkipsOnFailure` / `SkipsFailures` | skip failing rows instead of stopping |
| `WithSheetSelection` / `WithMultipleSheetImports` | a sheet by index or name, or an import per sheet |

Cells come as `int`, `double`, `bool` or `String`, an empty one as `null`. A date cell is its
Excel serial number, as Laravel Excel returns it: `ExcelDate.toDateTime`
turns that number into a `DateTime`. A workbook saved with the 1904 date
system (an option of Excel for Mac) holds serials 1,462 days lower. Within
an import, `ExcelDate` knows the system of the workbook that is imported.
Rows that you use after the import, in a queued job or from `Excel.toArray`
do not say it: convert the dates in the import, or pass
`date1904: await Excel.date1904(source)` to `ExcelDate.toDateTime`. An export
writes the 1900 system, so give it the `DateTime`, not the number of the row.
A formula cell gives the value Excel computed when the file was saved. In a CSV, `true` and
`false` (in any case) become booleans and numeric text becomes a number
unless it has a leading zero (`0123` stays text), as PhpSpreadsheet reads
it, and the delimiter is detected among `,`, `;`, tab and `|`.

`Excel.toArray(source, headingRow: true)` returns every sheet's rows.

A worksheet holds at most 16 384 columns (`A` to `XFD`, `maxColumns`), as
the format and Excel allow: a cell past `XFD` makes the read fail with a
`FormatException` instead of padding the row up to it. A text that a
workbook has once for several cells is read up to 32 767 characters, the
most that Excel puts in a cell, as in Laravel.

### Formats

| File | Read as | Chosen by |
| :-- | :-- | :-- |
| `.xlsx` (Excel 2007 and later) | a workbook, every sheet | the name, or `type: ExcelType.xlsx` |
| `.xls`, `.xlt` (Excel 97-2003, BIFF8) | a workbook, every worksheet | the content, whatever the name or `type:` |
| `.csv`, `.txt` | CSV | the name, or `type: ExcelType.csv` |
| `.tsv` | tab-separated values | the name, or `type: ExcelType.tsv` |
| a workbook of Excel 5.0/95 (BIFF5) | not read | |
| a workbook with a password to open | not read | |
| another OLE2 file (`.doc`, `.ppt`) | not read | |

The type follows the name (the upload's client name, the path on the
disk) unless `type:` says otherwise; bytes need `type:`, and another
name throws an `ArgumentError`. Before the name, `Excel.import` and
`Excel.toArray` read the first bytes. An OLE2 compound file, which is
what Excel 97-2003 saves as `.xls` and what Excel saves when a workbook
is encrypted with a password, is read as a `.xls` when its directory has
a `Workbook` stream, whatever the name or `type:` say. Any other OLE2
file throws `UnsupportedSpreadsheetFormatException` before a row is read
or a transaction is opened. Its `format` is `.xls (Excel 5.0/95, BIFF5)`
for a `Book` stream, `a password-protected workbook` for the
`EncryptionInfo` and `EncryptedPackage` streams, and `an OLE2 compound
file that is not an Excel workbook` otherwise. A `.xls` encrypted with a
password (a `FILEPASS` record) throws the password one when it is read.
A file named `.xls` that is not an OLE2 file, or a damaged one, throws
`XlsFormatException`. `XlsxReader.open` throws a `ZipFormatException`
for a `.xls`, which `XlsReader` reads.

A `.xls` gives the values a `.xlsx` gives: a whole number as an `int`,
another as a `double`, a date as its serial number (see `ExcelDate`), a
boolean, text, a formula's saved result, and an error cell as its text
(`#DIV/0!`). Hidden worksheets are read; chart sheets, macro sheets,
formats and styles are not. Daravel does not write `.xls`:
`Excel.download`, `Excel.store`, `Excel.raw` and `Excel.stream` with
`ExcelType.xls` throw an `UnsupportedError`.

Unlike a `.xlsx`, a `.xls` is read into memory: its `Workbook` stream
whole (at most 256 MiB, `XlsReader.maxStreamBytes`), and each sheet's
cells before its first row. A BIFF8 sheet holds at most 65,536 rows of
256 columns, and a cell past column 256 is an `XlsFormatException`. So
is a workbook that lists more than 1,024 sheets (`XlsReader.maxSheets`),
or whose sheets hold more than 4,194,304 cells in all
(`XlsReader.maxCells`, 32 MiB): each row counts once, plus its cells up
to its last one, the empty ones before it included. So is a shared
string table that lists more strings than that
(`XlsReader.maxSharedStrings`).

Laravel Excel reads `.xls` with PhpSpreadsheet's `Xls` reader, Excel
5.0/95 files included; Daravel reads them from Excel 97 on. The
exception's `message` names the format found, the formats Daravel reads
and what to do, for a user or a log:

```text
Cannot read "posts.xls": it is .xls (Excel 5.0/95, BIFF5), which Daravel does not read. Daravel reads .xlsx (Excel 2007 and later), .xls (Excel 97-2003), .csv and .tsv (.txt is read as CSV). Open it in Excel and save it as .xlsx (Excel Workbook).
```

A password-protected workbook says `it is a password-protected
workbook` and asks to remove the password before saving it as `.xlsx`.
`e.format` and `e.fileName` hold the parts.

To answer a 422 instead, validate as the route above does:

- `mimes(['xlsx', 'xls', 'csv', 'txt'])` reads the content. An OLE2 file
  with a `Workbook` or `Book` stream is `xls` whatever it is called,
  renamed `.xlsx` included (see [File uploads](validation.md#file-uploads)),
  so `mimes:xlsx,xls` ported from Laravel takes a `.xls` workbook, as in
  Laravel. A password-protected `.xlsx`, a `.doc` and a `.ppt` are
  refused; a workbook of Excel 5.0/95, or a `.xls` with a password, is
  `xls` and reaches the exception above.
- `extensions(['xlsx', 'xls', 'csv', 'tsv', 'txt'])` reads the client's
  file name, and refuses text that `mimes` lets through as `txt` when its
  name says another type, such as `.md`. Text named `.xls` passes both
  rules and throws `XlsFormatException` when read.

An application that prefers the exception's message can catch it and
throw `ValidationException.withMessages({'spreadsheet': [e.message]})`.

## Commands

```dart
// bootstrap/commands.dart
import 'package:daravel_excel/commands.dart';

final List<CommandFactory> commands = [...excelCommands];
```

```bash
dartisan make:export StudentsExport --model=Student   # lib/app/exports/
dartisan make:import StudentsImport --model=Student   # lib/app/imports/
```

## Queues

Exports are classes of your application, so a queued export is a job of
yours that calls `Excel.store` (registered in `bootstrap/jobs.dart` like
any job):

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

## Memory

`bench/bin/excel_memory.dart` writes ten columns of mixed types (an AOT
build, Windows 11, Dart 3.13.4):

| Rows | Type | File | Time | Peak memory |
| --: | :-- | --: | --: | --: |
| 10 000 | XLSX | 0.5 MB | 0.2 s | 24 MB |
| 100 000 | XLSX | 5.0 MB | 1.9 s | 24 MB |
| 500 000 | XLSX | 25.1 MB | 9.9 s | 24 MB |
| 500 000 | CSV | 82.4 MB | 2.4 s | 24 MB |

The memory is the process's whole peak, the runtime included; it does not
grow with the rows. Reading streams a sheet the same way; the shared
strings of an XLSX (text that Excel stores once per workbook) are held in
memory while the workbook is read. They may have at most 256 MiB of XML
(`XlsxReader.maxPartBytes`), and so may one row of a sheet; more is a
`ZipFormatException`. A sheet may have any size. A row of a CSV may have at most
268,435,456 characters; more, such as after a quote that is never closed, is a
`FormatException`. A `.xls` is not streamed: see [Formats](#formats).

## Laravel Excel files

`bench/interop/excel.sh` runs Laravel 12 with maatwebsite/excel 3.1 and
Daravel: each reads the XLSX and CSV files the other writes, with text,
numbers, booleans, empty cells and dates.

## Laravel equivalents

More of Laravel that this works with, and the API to look up on pub.dev.

| Laravel | Daravel | API | Note |
| :-- | :-- | :-- | :-- |
| `php artisan make:export UsersExport --model=User` | `dartisan make:export UsersExport --model=User` | `MakeExportCommand` |  |
