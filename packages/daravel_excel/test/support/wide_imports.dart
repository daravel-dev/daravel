import 'package:daravel/daravel.dart';
import 'package:daravel_excel/daravel_excel.dart';
import 'package:daravel_excel/src/zip.dart';

/// A workbook of one sheet with [rows] as its XML; its bytes.
Future<List<int>> workbook(String rows) async {
  final writer = ZipStreamWriter.buffered();
  for (final (path, xml) in [
    (
      'xl/_rels/workbook.xml.rels',
      '<Relationships><Relationship Id="rId1" Type="http://x/worksheet" '
          'Target="worksheets/sheet1.xml"/></Relationships>',
    ),
    (
      'xl/workbook.xml',
      '<workbook><sheets><sheet name="a" r:id="rId1"/></sheets></workbook>',
    ),
    (
      'xl/worksheets/sheet1.xml',
      '<worksheet><sheetData>$rows</sheetData></worksheet>',
    ),
  ]) {
    writer.entry(path)
      ..addString(xml)
      ..close();
  }
  writer.finish();
  return [for (final part in writer.take()) ...part];
}

/// An import that keeps what it got.
abstract base class WideImport with WithHeadingRow {
  final List<Map<String, Object?>> rows = [];
  final List<Failure> failed = [];

  int get count => rows.length + failed.length;
}

/// One of each kind.
List<WideImport> wideImports() => [
  _Collection(),
  _Chunks(),
  _Rows(),
  _Models(),
  _Batches(),
  _Valid(),
];

base class _Collection extends WideImport implements ToCollection {
  @override
  void collection(List<Map<String, Object?>> rows) => this.rows.addAll(rows);
}

final class _Chunks extends _Collection implements WithChunkReading {
  @override
  int get chunkSize => 300;
}

base class _Rows extends WideImport implements OnEachRow {
  @override
  void onRow(ExcelRow row) => rows.add(row.values);
}

base class _Models extends WideImport implements ToModel {
  @override
  Model? model(Map<String, Object?> row) {
    rows.add(row);
    return null;
  }
}

final class _Batches extends _Models implements WithBatchInserts {
  @override
  int get batchSize => 300;
}

/// Half of the rules are for a heading that rows may lack.
final class _Valid extends _Rows implements WithValidation, SkipsOnFailure {
  @override
  Map<String, Object> rules() => {
    'name': 'nullable|string|max:5',
    '*.far': 'required|integer',
  };

  @override
  void onFailure(List<Failure> failures) => failed.addAll(failures);
}
