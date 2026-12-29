import 'package:xml/xml_events.dart';

import 'cells.dart';
import 'format.dart';
import 'names.dart';
import 'sheet_rows.dart';
import 'xls_reader.dart' show XlsReader;
import 'xml_chunks.dart';
import 'zip.dart';

/// A sheet of a workbook: its [name] and where its XML lives.
final class SheetInfo {
  /// The sheet [name] of a workbook.
  const SheetInfo(this.name, this._path);

  /// The sheet's name.
  final String name;
  final String _path;
}

/// Reads an XLSX workbook: its sheets in order, and each sheet's rows as a
/// stream. Numbers come as `int` or `double` (a date cell is its serial
/// number, as Laravel Excel returns it; see [ExcelDate]), booleans as
/// `bool`, text as `String`, a formula as its cached result.
final class XlsxReader {
  XlsxReader._(this._zip, this.sheets, this._shared, this.date1904);

  final ZipReader _zip;

  /// The workbook's sheets.
  final List<SheetInfo> sheets;

  /// Whether the workbook counts its dates from 1904 (`workbookPr
  /// date1904`, an option of Excel for Mac): its date serials are then
  /// 1,462 days lower than in the 1900 system. Pass it to
  /// [ExcelDate.toDateTime], which knows it only within an import.
  final bool date1904;
  final List<String> _shared;

  /// The most XML, inflated, that is held at once: of a part loaded whole
  /// (workbook, relationships, shared strings), or of one row of a sheet. A
  /// larger one is a [ZipFormatException].
  static const int maxPartBytes = 256 * 1024 * 1024;

  /// The most relationships of a workbook: one for each sheet and a few more.
  /// All are kept until the workbook is open. A workbook with more is a
  /// [ZipFormatException].
  static const int _maxRelationships = 65536;

  /// Opens the workbook in [source]. A legacy `.xls` workbook throws a
  /// [ZipFormatException] that names [XlsReader]; another OLE2 compound
  /// file (a password-protected workbook, a `.doc`),
  /// [UnsupportedSpreadsheetFormatException]; any other file that is not
  /// an XLSX workbook, a [ZipFormatException].
  static Future<XlsxReader> open(RandomAccessSource source) async {
    if (await isXlsWorkbook(source)) {
      throw const ZipFormatException(
        'Not an XLSX workbook: it is a legacy .xls workbook (Excel '
        '97-2003), which XlsReader reads.',
      );
    }
    final zip = await ZipReader.open(source);
    if (!zip.entries.containsKey('xl/workbook.xml')) {
      await zip.close();
      throw const ZipFormatException(
        'Not an XLSX workbook: xl/workbook.xml is missing.',
      );
    }
    final rels = mapOfNames<(String, String)>();
    if (zip.entries.containsKey('xl/_rels/workbook.xml.rels')) {
      final own = OwnElements('xl/_rels/workbook.xml.rels');
      await for (final event in _part(zip, own.path)) {
        if (event is XmlEndElementEvent) {
          own.end(event);
        }
        if (event is XmlStartElementEvent &&
            own.start(event) == 'Relationship') {
          final id = attributeOf(event, 'Id');
          final target = attributeOf(event, 'Target');
          final type = attributeOf(event, 'Type') ?? '';
          if (id != null && target != null) {
            if (rels.length == _maxRelationships) {
              throw const ZipFormatException(
                'The workbook has more than $_maxRelationships relationships.',
              );
            }
            rels[id] = (type, _resolve(target));
          }
        }
      }
    }
    final sheets = <SheetInfo>[];
    final paths = setOfNames();
    bool? date1904;
    final own = OwnElements('xl/workbook.xml');
    await for (final event in _part(zip, own.path)) {
      if (event is XmlEndElementEvent) {
        own.end(event);
      }
      if (event is! XmlStartElementEvent) {
        continue;
      }
      final name = own.start(event);
      if (name == 'workbookPr' && date1904 == null) {
        date1904 = _isTrue(attributeOf(event, 'date1904'));
      }
      if (name == 'sheet') {
        final id = event.attributes
            .where((attribute) => localName(attribute.name) == 'id')
            .firstOrNull
            ?.value;
        final path = id == null ? null : rels[id]?.$2;
        if (path != null) {
          // It would be read once for each of them, and a sheet takes a few
          // dozen bytes here.
          if (!paths.add(path)) {
            throw ZipFormatException('Two sheets of the workbook are $path.');
          }
          sheets.add(
            SheetInfo(
              attributeOf(event, 'name') ?? 'Sheet${sheets.length + 1}',
              path,
            ),
          );
        }
      }
    }
    final shared = <String>[];
    final sharedPath = rels.values
        .where((rel) => rel.$1.endsWith('/sharedStrings'))
        .map((rel) => rel.$2)
        .firstOrNull;
    if (sharedPath != null && zip.entries.containsKey(sharedPath)) {
      var text = StringBuffer();
      var inItem = false;
      var inText = false;
      var phonetic = 0;
      final own = OwnElements(sharedPath);
      await for (final event in _part(zip, sharedPath)) {
        switch (event) {
          case XmlStartElementEvent(:final isSelfClosing):
            switch (own.start(event)) {
              case 'si':
                text = StringBuffer();
                inItem = !isSelfClosing;
                if (isSelfClosing) {
                  shared.add('');
                }
              case 'rPh':
                if (!isSelfClosing) phonetic++;
              case 't':
                inText = !isSelfClosing;
            }
          case XmlEndElementEvent():
            switch (own.end(event)) {
              // Once for each `<si>`: no copy of the text for a lone `</si>`.
              case 'si' when inItem:
                inItem = false;
                // The file has it once, and any number of cells refer to it.
                shared.add(
                  cutText(unescapeControls(text.toString()), maxCellLength),
                );
              case 'rPh':
                phonetic--;
              case 't':
                inText = false;
            }
          case XmlTextEvent(:final value) || XmlCDATAEvent(:final value)
              when inText && phonetic == 0 && !own.inExtension:
            text.write(value);
          default:
        }
      }
    }
    return XlsxReader._(zip, sheets, shared, date1904 ?? false);
  }

  /// The rows of [sheet], in order, with their row numbers.
  Stream<SheetRow> rows(SheetInfo sheet) async* {
    final rows = SheetRows(sheet._path, _shared, maxHeld: maxPartBytes);
    await for (final chunk in _zip.read(sheet._path)) {
      for (final row in rows.add(chunk)) {
        yield row;
      }
    }
    for (final row in rows.close()) {
      yield row;
    }
  }

  /// Closes the file.
  Future<void> close() => _zip.close();

  /// The XML events of [path], a part that is held whole.
  static Stream<XmlEvent> _part(ZipReader zip, String path) =>
      _batches(zip, path).expand((events) => events);

  static Stream<Iterable<XmlEvent>> _batches(
    ZipReader zip,
    String path,
  ) async* {
    final xml = XmlChunks(path);
    await for (final chunk in zip.read(path, maxBytes: maxPartBytes)) {
      final events = xml.add(chunk);
      events.forEach(xml.pass);
      yield events;
    }
    yield xml.close();
  }

  /// Whether PhpSpreadsheet takes [value], an xsd:boolean, for true (its
  /// `Reader\Xlsx::boolean`): `TRUE` too, and any number that is not `0`.
  static bool _isTrue(String? value) => switch (value) {
    null || '0' => false,
    'true' || 'TRUE' => true,
    _ => double.tryParse(value)?.isFinite ?? false,
  };

  /// A relationship target relative to `xl/`, or absolute from the root.
  static String _resolve(String target) =>
      target.startsWith('/') ? target.substring(1) : 'xl/$target';
}
