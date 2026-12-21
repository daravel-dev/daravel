// Formats Daravel does not read (#719): a password-protected workbook, a
// workbook of Excel 5.0/95 or another OLE2 compound file is refused with
// UnsupportedSpreadsheetFormatException before any row is read, whatever
// its name says. A legacy .xls workbook (BIFF8) is read, by its content.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel_excel/daravel_excel.dart';
import 'package:daravel_excel/src/zip.dart' show ZipStreamWriter;
import 'package:test/test.dart';

import 'support/xls_samples.dart';

final class Note extends Model {
  static final ModelDefinition<Note> definition = ModelDefinition<Note>(
    table: 'notes',
    factory: Note.new,
    fillable: ['body'],
  );

  @override
  ModelDefinition<Note> get modelDefinition => Note.definition;
}

final class CreateNotes extends Migration {
  const CreateNotes();

  @override
  String get name => '2026_01_01_000000_create_notes';

  @override
  Future<void> up(SchemaBuilder schema) => schema.create('notes', (table) {
    table.id();
    table.text('body').nullable();
    table.timestamps();
  });

  @override
  Future<void> down(SchemaBuilder schema) => schema.dropIfExists('notes');
}

/// Saves every row's first cell, and counts the rows it was given.
final class NotesImport implements ToModel {
  int rows = 0;

  @override
  Model? model(Map<String, Object?> row) {
    rows++;
    return Note.definition.newInstance({'body': '${row['0']}'});
  }
}

const List<int> _magic = [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1];

/// A tiny OLE2 compound file (version 3, 512-byte sectors): the header,
/// one FAT sector (sector 0) and the directory, four entries a sector:
/// the root entry and an empty stream per name of [streams] (a storage
/// for a name in [storages]). Each entry is a child of the root, linked
/// as the right sibling of the one before, unless [parents] puts it under
/// a storage. The directory's sectors are chained backwards (it starts at
/// the last one), so only a reader that follows the FAT finds the later
/// entries.
Uint8List ole2([
  List<String> streams = const ['Workbook'],
  Set<String> storages = const {},
  Map<String, String> parents = const {},
]) {
  final names = ['Root Entry', ...streams];
  final sectors = (names.length + 3) ~/ 4;
  final file = Uint8List(512 * (2 + sectors));
  final data = ByteData.sublistView(file);
  file.setRange(0, 8, _magic);
  data
    ..setUint16(24, 0x003E, Endian.little) // minor version
    ..setUint16(26, 3, Endian.little) // major version
    ..setUint16(28, 0xFFFE, Endian.little) // byte order
    ..setUint16(30, 9, Endian.little) // 2^9 = 512-byte sectors
    ..setUint16(32, 6, Endian.little) // 64-byte mini sectors
    ..setUint32(44, 1, Endian.little) // one FAT sector
    ..setUint32(48, sectors, Endian.little) // the directory's first sector
    ..setUint32(56, 4096, Endian.little) // mini stream cutoff
    ..setUint32(60, 0xFFFFFFFE, Endian.little) // no mini FAT
    ..setUint32(68, 0xFFFFFFFE, Endian.little); // no DIFAT sector
  for (var i = 0; i < 109; i++) {
    data.setUint32(76 + i * 4, i == 0 ? 0 : 0xFFFFFFFF, Endian.little);
  }
  // The FAT: sector 0 is the FAT itself, then sectors .. 2 -> 1 -> end.
  for (var i = 0; i < 128; i++) {
    data.setUint32(512 + i * 4, switch (i) {
      0 => 0xFFFFFFFD,
      1 => 0xFFFFFFFE,
      _ when i <= sectors => i - 1,
      _ => 0xFFFFFFFF,
    }, Endian.little);
  }
  for (var e = 0; e < names.length; e++) {
    final sector = sectors - e ~/ 4;
    final at = (sector + 1) * 512 + (e % 4) * 128;
    final name = names[e];
    for (var c = 0; c < name.length; c++) {
      data.setUint16(at + c * 2, name.codeUnitAt(c), Endian.little);
    }
    data
      ..setUint16(at + 64, (name.length + 1) * 2, Endian.little)
      // The root storage, a storage, or a stream.
      ..setUint8(at + 66, e == 0 ? 5 : (storages.contains(name) ? 1 : 2))
      // No left sibling, right sibling or child unless linked below.
      ..setUint32(at + 68, 0xFFFFFFFF, Endian.little)
      ..setUint32(at + 72, 0xFFFFFFFF, Endian.little)
      ..setUint32(at + 76, 0xFFFFFFFF, Endian.little)
      ..setUint32(at + 116, 0xFFFFFFFE, Endian.little); // no data
  }
  int entryAt(int e) => (sectors - e ~/ 4 + 1) * 512 + (e % 4) * 128;
  // Each storage's children (the root's, at 0), chained as right siblings.
  final children = <int, List<int>>{};
  for (var e = 1; e < names.length; e++) {
    final parent = parents[names[e]];
    children
        .putIfAbsent(parent == null ? 0 : names.indexOf(parent), () => [])
        .add(e);
  }
  for (final MapEntry(key: parent, value: list) in children.entries) {
    data.setUint32(entryAt(parent) + 76, list.first, Endian.little);
    for (var i = 0; i + 1 < list.length; i++) {
      data.setUint32(entryAt(list[i]) + 72, list[i + 1], Endian.little);
    }
  }
  return file;
}

/// A workbook saved with "Encrypt with Password": Excel stores the
/// encrypted .xlsx in an OLE2 compound file.
Uint8List encrypted() => ole2(
  ['\u0006DataSpaces', 'EncryptionInfo', 'EncryptedPackage'],
  {'\u0006DataSpaces'},
);

Matcher _unsupported(String format, {String? fileName}) =>
    isA<UnsupportedSpreadsheetFormatException>()
        .having((e) => e.format, 'format', format)
        .having((e) => e.fileName, 'fileName', fileName);

const String _biff5 = '.xls (Excel 5.0/95, BIFF5)';
const String _password = 'a password-protected workbook';
const String _other = 'an OLE2 compound file that is not an Excel workbook';

/// Why an empty Workbook stream cannot be read.
const String _noBof = 'The Workbook stream does not start with a BOF record.';

Matcher _xlsFormat(String message) =>
    isA<XlsFormatException>().having((e) => e.message, 'message', message);

void main() {
  late Directory dir;
  late Application app;

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('daravel_excel_xls_');
    app = Application.configure(basePath: dir.path)
        .withEnv({
          'APP_ENV': 'testing',
          'LOG_LEVEL': 'error',
          'DB_DATABASE': '${dir.path}/app.sqlite',
        })
        .withMigrations(const [CreateNotes()])
        .create();
    await app.boot();
    await app.run(() => App.make<Migrator>().run());
  });

  tearDown(() async {
    await app.shutdown();
    dir.deleteSync(recursive: true);
  });

  /// Runs [body] in the app, and checks that it saved no note.
  Future<void> nothingSaved(Future<void> Function() body) => app.run(() async {
    await body();
    expect(await Note.definition.query().count(), 0);
  });

  group('a legacy .xls workbook', () {
    /// The rows of the first sheet of [sample], keyed by column.
    final rows = [
      for (final (_, cells) in sampleRows)
        {for (var i = 0; i < cells.length; i++) '$i': cells[i]},
    ];

    test('is read by its content: named .xls, .xlsx, .csv, or bytes of any '
        'type', () async {
      for (final name in ['p.xls', 'p.xlsx', 'p.csv', 'p']) {
        final [first, hidden] = await Excel.toArray(
          UploadedFile.fromBytes(sample(), name: name),
        );
        expect(first, rows, reason: name);
        expect(hidden, [
          {'0': 'hidden but read'},
        ]);
      }
      for (final type in ExcelType.values) {
        final [first, _] = await Excel.toArray(sample(), type: type);
        expect(first, rows, reason: '$type');
      }
      await app.run(() async {
        final import = NotesImport();
        await Excel.import(
          import,
          UploadedFile.fromBytes(sample(), name: 'p.csv'),
        );
        expect(import.rows, rows.length);
        expect(await Note.definition.query().count(), rows.length);
      });
    });

    test('one that cannot be read throws XlsFormatException, and nothing is '
        'saved', () async {
      final import = NotesImport();
      await nothingSaved(() async {
        // An empty Workbook stream; the signature alone.
        for (final (bytes, reason) in [
          (ole2(), _noBof),
          (
            _magic,
            'Not an .xls workbook: the file is not an OLE2 compound '
                'file.',
          ),
        ]) {
          await expectLater(
            Excel.import(import, UploadedFile.fromBytes(bytes, name: 'p.xls')),
            throwsA(_xlsFormat(reason)),
          );
          await expectLater(
            Excel.toArray(bytes, type: ExcelType.csv),
            throwsA(_xlsFormat(reason)),
          );
        }
      });
      expect(import.rows, 0);
    });

    test('a file on a disk, and an upload kept on disk', () async {
      final disk = Storage.fake('uploads');
      await disk.put('in/p.xls', sample());
      final [fromDisk, _] = await Excel.toArray('in/p.xls', disk: 'uploads');
      expect(fromDisk, rows);
      final path = '${dir.path}/upload';
      File(path).writeAsBytesSync(sample());
      final [uploaded, _] = await Excel.toArray(
        UploadedFile.temporary(
          path: path,
          clientName: 'p.xlsx',
          clientMimeType: 'application/octet-stream',
          size: File(path).lengthSync(),
          header: const [],
        ),
      );
      expect(uploaded, rows);
    });

    test('a name ending in .xls without the signature', () async {
      // Read as a .xls by its name, which it is not.
      for (final name in ['p.XLS', 'p.xlt']) {
        await expectLater(
          Excel.toArray(
            UploadedFile.fromBytes(utf8.encode('a,b\n1,2\n'), name: name),
          ),
          throwsA(
            isA<XlsFormatException>().having(
              (e) => e.message,
              'message',
              'Not an .xls workbook: the file is not an OLE2 compound file.',
            ),
          ),
        );
      }
      // A type given says how to read it, as before.
      final [rows] = await Excel.toArray(
        UploadedFile.fromBytes(utf8.encode('a,b\n1,2\n'), name: 'p.xls'),
        type: ExcelType.csv,
      );
      expect(rows.last, {'0': 1, '1': 2});
    });

    test('XlsxReader leaves it to XlsReader', () async {
      await expectLater(
        XlsxReader.open(RandomAccessSource.bytes(sample())),
        throwsA(
          isA<ZipFormatException>().having(
            (e) => e.message,
            'message',
            contains('XlsReader reads'),
          ),
        ),
      );
    });
  });

  group('a password-protected workbook', () {
    test('has its own message, whatever its name', () async {
      final import = NotesImport();
      await nothingSaved(() async {
        for (final name in ['p.xlsx', 'p.xls', 'p.csv']) {
          await expectLater(
            Excel.import(
              import,
              UploadedFile.fromBytes(encrypted(), name: name),
            ),
            throwsA(_unsupported(_password, fileName: name)),
          );
        }
        await expectLater(
          Excel.toArray(encrypted(), type: ExcelType.xlsx),
          throwsA(_unsupported(_password)),
        );
      });
      expect(import.rows, 0);
    });

    test('found past the first directory sector', () async {
      // Eight entries: the directory takes two sectors, chained by the FAT.
      final file = ole2([
        'A',
        'B',
        'C',
        'D',
        'E',
        'EncryptionInfo',
        'EncryptedPackage',
      ]);
      await expectLater(
        Excel.toArray(file, type: ExcelType.xlsx),
        throwsA(_unsupported(_password)),
      );
    });

    test('needs both streams', () async {
      // A workbook with one of the two is a .xls, not an encrypted one:
      // read as one, and this one's Workbook stream is empty.
      for (final streams in [
        ['Workbook', 'EncryptionInfo'],
        ['Workbook', 'EncryptedPackage'],
      ]) {
        await expectLater(
          Excel.toArray(ole2(streams), type: ExcelType.xlsx),
          throwsA(_xlsFormat(_noBof)),
          reason: '$streams',
        );
      }
    });

    test('as streams, not storages', () async {
      final storages = ole2(
        ['Workbook', 'EncryptionInfo', 'EncryptedPackage'],
        {'EncryptionInfo', 'EncryptedPackage'},
      );
      await expectLater(
        Excel.toArray(storages, type: ExcelType.xlsx),
        throwsA(_xlsFormat(_noBof)),
      );
    });

    test('found through the DIFAT, past the FAT the header lists', () async {
      // The directory's second sector is linked in FAT sector 110, which
      // only the DIFAT lists: 109 x 128 sectors (about 7 MB) in.
      await expectLater(
        XlsxReader.open(_SparseOle2()),
        throwsA(_unsupported(_password)),
      );
    });
  });

  group('another OLE2 file', () {
    test('is refused as not a workbook', () async {
      final word = ole2(['WordDocument', '\u0001CompObj']);
      await expectLater(
        Excel.toArray(UploadedFile.fromBytes(word, name: 'p.xlsx')),
        throwsA(_unsupported(_other, fileName: 'p.xlsx')),
      );
      try {
        await Excel.toArray(word, type: ExcelType.csv);
        fail('expected UnsupportedSpreadsheetFormatException');
      } on UnsupportedSpreadsheetFormatException catch (e) {
        expect(
          e.message,
          'Cannot read the file: it is an OLE2 compound file that is not an '
          'Excel workbook, which Daravel does not read. Daravel reads .xlsx '
          '(Excel 2007 and later), .xls (Excel 97-2003), .csv and .tsv (.txt '
          'is read as CSV). If '
          'it holds a spreadsheet, open that in Excel and save it as .xlsx '
          '(Excel Workbook).',
        );
      }
    });

    test('a Book stream alone makes a workbook of Excel 5.0/95, a storage '
        'does not', () async {
      await expectLater(
        Excel.toArray(ole2(['Book']), type: ExcelType.xlsx),
        throwsA(_unsupported(_biff5)),
      );
      for (final name in ['Workbook', 'Book']) {
        await expectLater(
          Excel.toArray(ole2([name], {name}), type: ExcelType.xlsx),
          throwsA(_unsupported(_other)),
          reason: name,
        );
      }
    });

    test('only the streams at the root count, named in any case', () async {
      // A Word document holding a workbook: the Workbook stream is the
      // embedded object's, in a storage under the root.
      final word = ole2(
        ['WordDocument', 'ObjectPool', '_1', 'Workbook'],
        {'ObjectPool', '_1'},
        {'_1': 'ObjectPool', 'Workbook': '_1'},
      );
      await expectLater(
        Excel.toArray(word, type: ExcelType.xlsx),
        throwsA(_unsupported(_other)),
      );
      // Names compare without case, as the format says: an upper-case
      // WORKBOOK is the workbook (this one is empty).
      await expectLater(
        Excel.toArray(ole2(['WORKBOOK']), type: ExcelType.xlsx),
        throwsA(_xlsFormat(_noBof)),
      );
      for (final streams in [
        ['BOOK'],
        ['book'],
      ]) {
        await expectLater(
          Excel.toArray(ole2(streams), type: ExcelType.xlsx),
          throwsA(_unsupported(_biff5)),
          reason: '$streams',
        );
      }
      await expectLater(
        Excel.toArray(
          ole2(['ENCRYPTIONINFO', 'encryptedpackage']),
          type: ExcelType.xlsx,
        ),
        throwsA(_unsupported(_password)),
      );
    });

    test('a directory that cannot be read is read as a .xls, which '
        'fails', () async {
      // The directory's first sector is past the end of the file.
      final file = ole2();
      ByteData.sublistView(file).setUint32(48, 1000, Endian.little);
      await expectLater(
        Excel.toArray(file, type: ExcelType.xlsx),
        throwsA(isA<XlsFormatException>()),
      );
    });
  });

  test('the message names the format, what Daravel reads, the fix', () {
    const e = UnsupportedSpreadsheetFormatException(_biff5, fileName: 'p.xls');
    expect(
      e.message,
      'Cannot read "p.xls": it is .xls (Excel 5.0/95, BIFF5), which '
      'Daravel does not read. Daravel reads .xlsx (Excel 2007 and later), '
      '.xls (Excel 97-2003), .csv and .tsv (.txt is read as CSV). Open it in '
      'Excel and save it as .xlsx (Excel Workbook).',
    );
    expect(e.toString(), 'UnsupportedSpreadsheetFormatException: ${e.message}');
    expect(
      const UnsupportedSpreadsheetFormatException(_biff5).message,
      startsWith('Cannot read the file: it is .xls'),
    );
  });

  test('the password message says to remove the password', () async {
    try {
      await Excel.toArray(encrypted(), type: ExcelType.xlsx);
      fail('expected UnsupportedSpreadsheetFormatException');
    } on UnsupportedSpreadsheetFormatException catch (e) {
      expect(
        e.message,
        'Cannot read the file: it is a password-protected workbook, which '
        'Daravel does not read. Daravel reads .xlsx (Excel 2007 and later), '
        '.xls (Excel 97-2003), .csv and .tsv (.txt is read as CSV). Open it '
        'in Excel, remove the '
        'password (File > Info > Protect Workbook > Encrypt with Password) '
        'and save it as .xlsx.',
      );
    }
  });

  test('validation types a .xls by its content, and reads its name', () async {
    Future<bool> passes(UploadedFile file, RuleBuilder rule) async =>
        (await app.run(() => Validator({'f': file}, {'f': rule}).run()))
            .isEmpty;
    final csv = utf8.encode('a,b\n1,2\n');
    final content = Rules.required().file().mimes(['xlsx', 'csv', 'txt']);
    // `mimes:xlsx,xls`, as a Laravel application writes it.
    final laravel = Rules.required().file().mimes(['xlsx', 'xls']);
    expect(
      await passes(UploadedFile.fromBytes(csv, name: 'p.csv'), content),
      isTrue,
    );
    final workbook = File('test/fixtures/xlwt_workbook.xls').readAsBytesSync();
    for (final name in ['p.xls', 'p.xlsx', 'p.csv']) {
      // An OLE2 file with a Workbook stream is `xls`, whatever its name.
      final file = UploadedFile.fromBytes(workbook, name: name);
      expect(await passes(file, content), isFalse, reason: name);
      expect(await passes(file, laravel), isTrue, reason: name);
      final locked = UploadedFile.fromBytes(encrypted(), name: name);
      // Typed by its streams: encrypted, not an unknown OLE2 file.
      expect(locked.mimeType, 'application/encrypted', reason: name);
      expect(await passes(locked, content), isFalse, reason: name);
      expect(await passes(locked, laravel), isFalse, reason: name);
      final word = UploadedFile.fromBytes(
        ole2(['WordDocument', '\u0001CompObj']),
        name: name,
      );
      expect(word.mimeType, 'application/msword', reason: name);
      expect(await passes(word, laravel), isFalse, reason: name);
    }
    // Text named .xls passes `mimes` (it is text), not `extensions`.
    final named = UploadedFile.fromBytes(csv, name: 'p.xls');
    expect(await passes(named, content), isTrue);
    expect(
      await passes(
        named,
        Rules.required().file().mimes(['xlsx', 'csv', 'txt']).extensions([
          'xlsx',
          'csv',
          'tsv',
          'txt',
        ]),
      ),
      isFalse,
    );
  });

  test('an application can turn the exception into a 422', () async {
    try {
      await Excel.toArray(UploadedFile.fromBytes(encrypted(), name: 'p.xls'));
      fail('expected UnsupportedSpreadsheetFormatException');
    } on UnsupportedSpreadsheetFormatException catch (e) {
      final error = ValidationException.withMessages({
        'spreadsheet': [e.message],
      });
      expect(error.status, 422);
      expect(error.errors['spreadsheet'], [e.message]);
    }
  });

  test('a file that is not a workbook is closed', () async {
    // The handles this process holds on [path], from /proc/self/fd. Other
    // suites run in this process and close theirs meanwhile: a listing
    // that meets a vanished entry is taken again.
    int handles(String path) {
      for (var attempt = 0; ; attempt++) {
        try {
          return Directory('/proc/self/fd')
              .listSync(followLinks: false)
              .where((fd) {
                try {
                  return Link(fd.path).targetSync() == path;
                } on FileSystemException {
                  return false;
                }
              })
              .length;
        } on FileSystemException {
          if (attempt == 9) {
            rethrow;
          }
        }
      }
    }

    final noWorkbook = ZipStreamWriter.buffered();
    noWorkbook.entry('a.txt')
      ..addString('not a workbook')
      ..close();
    noWorkbook.finish();
    final files = {
      'not-a-zip.xlsx': utf8.encode('not a zip at all'),
      'no-workbook.xlsx': [for (final c in noWorkbook.take()) ...c],
    };
    for (final MapEntry(key: name, value: bytes) in files.entries) {
      final path = File('${dir.path}/$name')..writeAsBytesSync(bytes);
      final real = path.resolveSymbolicLinksSync();
      UploadedFile upload() => UploadedFile.temporary(
        path: real,
        clientName: name,
        clientMimeType: 'application/octet-stream',
        size: bytes.length,
        header: const [],
      );
      await nothingSaved(() async {
        await expectLater(
          Excel.import(NotesImport(), upload()),
          throwsA(isA<ZipFormatException>()),
        );
      });
      expect(handles(real), 0, reason: 'import of $name');
      await expectLater(
        Excel.toArray(upload()),
        throwsA(isA<ZipFormatException>()),
      );
      expect(handles(real), 0, reason: 'toArray of $name');
    }
  }, testOn: 'linux');

  group('readable files are read as before', () {
    test('CSV, TSV and XLSX', () async {
      await app.run(() async {
        final import = NotesImport();
        await Excel.import(
          import,
          UploadedFile.fromBytes(utf8.encode('x\ny\n'), name: 'n.csv'),
        );
        await Excel.import(
          import,
          UploadedFile.fromBytes(utf8.encode('z\tw\n'), name: 'n.tsv'),
        );
        final writer = XlsxWriter()
          ..startSheet('Sheet1')
          ..addRow(['v'])
          ..finish();
        await Excel.import(
          import,
          UploadedFile.fromBytes([
            for (final chunk in writer.take()) ...chunk,
          ], name: 'n.xlsx'),
        );
        expect(import.rows, 4);
        expect(await Note.definition.query().count(), 4);
      });
    });

    test('other files fail as they did', () async {
      await expectLater(
        Excel.toArray(utf8.encode('not a zip'), type: ExcelType.xlsx),
        throwsA(isA<ZipFormatException>()),
      );
      // The whole signature, not its start, makes an OLE2 file.
      final almost = ole2()..[7] = 0;
      await expectLater(
        Excel.toArray(almost, type: ExcelType.xlsx),
        throwsA(isA<ZipFormatException>()),
      );
      await expectLater(
        Excel.toArray(UploadedFile.fromBytes(ole2(), name: 'p.ods')),
        throwsA(isA<XlsFormatException>()),
        reason: 'the signature is read before the name',
      );
      await expectLater(
        Excel.toArray(UploadedFile.fromBytes([1, 2, 3], name: 'p.ods')),
        throwsA(isA<ArgumentError>()),
      );
      await expectLater(
        Excel.toArray(const <int>[1, 2, 3]),
        throwsA(isA<ArgumentError>()),
      );
    });
  });
}

/// An OLE2 file of 512-byte sectors whose directory starts at sector
/// 13952 (FAT sector 109, the first the header does not list) and goes on
/// at 13953; only the sectors that matter hold bytes, the rest read as
/// zeros, so nothing of its 7 MB is allocated.
final class _SparseOle2 implements RandomAccessSource {
  _SparseOle2() {
    final header = Uint8List(512);
    final h = ByteData.sublistView(header);
    header.setRange(0, 8, _magic);
    h
      ..setUint16(26, 3, Endian.little)
      ..setUint16(28, 0xFFFE, Endian.little)
      ..setUint16(30, 9, Endian.little)
      ..setUint32(44, 110, Endian.little) // FAT sectors
      ..setUint32(48, _first, Endian.little) // the directory
      ..setUint32(56, 4096, Endian.little) // the mini stream cutoff
      ..setUint32(60, 0xFFFFFFFE, Endian.little)
      ..setUint32(68, 110, Endian.little) // the DIFAT's first sector
      ..setUint32(72, 1, Endian.little);
    for (var i = 0; i < 109; i++) {
      h.setUint32(76 + i * 4, i + 1, Endian.little); // FAT in sectors 1-109
    }
    _sectors[-1] = header;
    // The DIFAT: FAT sector 109 is sector 111; no other DIFAT sector.
    final difat = Uint8List(512)..fillRange(0, 512, 0xFF);
    ByteData.sublistView(difat)
      ..setUint32(0, 111, Endian.little)
      ..setUint32(508, 0xFFFFFFFE, Endian.little);
    _sectors[110] = difat;
    // FAT sector 109 covers sectors 13952-14079: first -> second -> end.
    final fat = Uint8List(512)..fillRange(0, 512, 0xFF);
    ByteData.sublistView(fat)
      ..setUint32(0, _first + 1, Endian.little)
      ..setUint32(4, 0xFFFFFFFE, Endian.little);
    _sectors[111] = fat;
    final names = [
      'Root Entry',
      'A',
      'B',
      'C',
      'EncryptionInfo',
      'EncryptedPackage',
    ];
    for (var e = 0; e < names.length; e++) {
      final sector = _sectors.putIfAbsent(
        _first + e ~/ 4,
        () => Uint8List(512),
      );
      final d = ByteData.sublistView(sector);
      final at = (e % 4) * 128;
      for (var c = 0; c < names[e].length; c++) {
        d.setUint16(at + c * 2, names[e].codeUnitAt(c), Endian.little);
      }
      d
        ..setUint16(at + 64, (names[e].length + 1) * 2, Endian.little)
        ..setUint8(at + 66, e == 0 ? 5 : 2)
        // The root's child is the first entry; each entry's right
        // sibling is the next.
        ..setUint32(at + 68, 0xFFFFFFFF, Endian.little)
        ..setUint32(
          at + 72,
          e > 0 && e + 1 < names.length ? e + 1 : 0xFFFFFFFF,
          Endian.little,
        )
        ..setUint32(at + 76, e == 0 ? 1 : 0xFFFFFFFF, Endian.little)
        ..setUint32(at + 116, 0xFFFFFFFE, Endian.little);
    }
  }

  static const int _first = 109 * 128;
  final Map<int, Uint8List> _sectors = {};

  @override
  Future<int> length() async => (_first + 3) * 512;

  @override
  Future<Uint8List> read(int offset, int length) async {
    final out = Uint8List(length);
    for (var i = 0; i < length; i++) {
      final at = offset + i;
      out[i] = _sectors[at ~/ 512 - 1]?[at % 512] ?? 0;
    }
    return out;
  }

  @override
  Future<void> close() async {}
}
