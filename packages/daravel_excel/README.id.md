<!-- source: README.md -->
<!-- sha256:4c592aecb7a8 -->
<img src="https://raw.githubusercontent.com/daravel-dev/daravel/main/docs/brand/png/daravel-icon-128.png" alt="Daravel" width="64" align="right">

# daravel_excel

[English](https://github.com/daravel-dev/daravel/blob/main/packages/daravel_excel/README.md) · Bahasa Indonesia

Ekspor dan impor Excel (XLSX) dan CSV untuk [Daravel](https://pub.dev/packages/daravel),
dengan concern dari [Laravel Excel](https://docs.laravel-excel.com) 3.1.
Sheet di-stream: ekspor 500.000 baris memakai puncak memori 24 MB yang
sama dengan ekspor 10.000 baris.

```bash
dart pub add daravel_excel
```

Dengan `import 'package:daravel_excel/daravel_excel.dart';`:

<!-- include: packages/daravel_excel/test/guide_examples_test.dart#readme-excel -->
```dart
final class ScoresExport implements FromQuery, WithHeadings, WithMapping {
  @override
  Object query() => Student.query().orderBy(Student.cols.name);

  @override
  List<Object?> headings() => ['NISN', 'Name', 'Average'];

  @override
  List<Object?> map(Object? row) {
    final student = row as Student;
    return [student.nisn, student.name, student.averageScore];
  }
}

// routes/web.dart
void webRoutes(Router router) {
  router.get(
    '/students.xlsx',
    (_) => Excel.download(ScoresExport(), 'students.xlsx'),
  );
  router.post('/students/import', (request) async {
    final data = await request.validate({
      'spreadsheet': Rules.required()
          .file()
          .mimes(['xlsx', 'xls', 'csv', 'txt'])
          .extensions(['xlsx', 'xls', 'csv', 'tsv', 'txt']),
    });
    await Excel.import(StudentsImport(1), data.file('spreadsheet'));
    return Response.noContent();
  });
}
```
<!-- /include -->

`StudentsImport` adalah class impor (`ToModel`, `WithValidation`, ...)
seperti di panduan, dan `Excel.store(export, path, disk: 's3')` menulis
ekspor ke disk.

- Ekspor dari query (per chunk), collection, atau stream, dengan heading,
  mapping, judul sheet, beberapa sheet, format angka, dan lebar kolom;
  hasilnya bisa berupa download, file di disk (termasuk S3), atau bytes.
- Impor ke model (satu per satu atau per batch), collection, atau baris,
  dengan heading row, validasi Daravel per baris (failure membawa nomor
  baris di sheet dan dirender sebagai 422), skip failure, chunk, baris
  awal, limit, dan pemilihan sheet, dalam satu transaksi.
- XLSX ditulis dan dibaca dengan pipeline ZIP dan XML streaming sendiri;
  CSV ditulis dan dibaca seperti PhpSpreadsheet. Tersedia `make:export`
  dan `make:import`.

Dokumentasi: <https://github.com/daravel-dev/daravel/blob/main/docs/guide/id/excel.md>.

## Lisensi dan merek dagang
<!-- sha256:45e952f2f2c9 -->

MIT. "Laravel" adalah merek dagang Laravel Holdings Inc.; "Dart" adalah
merek dagang Google LLC; "Excel" adalah merek dagang Microsoft
Corporation. Laravel Excel adalah paket berlisensi MIT dari Spartner;
Daravel hanya mengikuti API-nya. Daravel adalah proyek independen, tidak
berafiliasi dengan dan tidak didukung oleh pihak mana pun di atas.
