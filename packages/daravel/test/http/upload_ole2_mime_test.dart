import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

const int _end = 0xFFFFFFFE;
const int _free = 0xFFFFFFFF;
const int _fatSect = 0xFFFFFFFD;

void _u32(Uint8List bytes, int at, int value) =>
    ByteData.sublistView(bytes).setUint32(at, value, Endian.little);

void _u16(Uint8List bytes, int at, int value) =>
    ByteData.sublistView(bytes).setUint16(at, value, Endian.little);

/// An OLE2 compound file (MS-CFB) whose directory holds a root entry and
/// [entries] (a name and its type: 2 a stream, 1 a storage), in order,
/// each a child of the root but those named in [inside], children of the
/// storage before them. Siblings are chained by their right links, or
/// with [leftLinks] by their left links from the last:
/// sector 0 is the FAT, [padding] sectors of filler come next, then the
/// directory. [shift] 12 makes a version 4 file of 4096-byte sectors.
/// [loop] links the directory's last sector back to its first.
Uint8List _cfb(
  List<(String, int)> entries, {
  int shift = 9,
  int padding = 0,
  bool loop = false,
  Set<String> inside = const {},
  bool leftLinks = false,
}) {
  final size = 1 << shift;
  final perDirSector = size ~/ 128;
  final all = [('Root Entry', 5), ...entries];
  final dirSectors = (all.length + perDirSector - 1) ~/ perDirSector;
  final dirStart = 1 + padding;
  final total = dirStart + dirSectors;
  assert(total <= size ~/ 4, 'one FAT sector holds the chains');
  final headerSize = shift == 12 ? 4096 : 512;
  final file = Uint8List(headerSize + total * size);
  file.setAll(0, const [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]);
  _u16(file, 24, 0x3E);
  _u16(file, 26, shift == 12 ? 4 : 3);
  _u16(file, 28, 0xFFFE);
  _u16(file, 30, shift);
  _u16(file, 32, 6);
  if (shift == 12) {
    _u32(file, 40, dirSectors);
  }
  _u32(file, 44, 1);
  _u32(file, 48, dirStart);
  _u32(file, 56, 4096);
  _u32(file, 60, _end);
  _u32(file, 68, _end);
  _u32(file, 76, 0);
  for (var i = 1; i < 109; i++) {
    _u32(file, 76 + i * 4, _free);
  }
  int offsetOf(int sector) => headerSize + sector * size;
  // The FAT: itself, filler free, the directory chained.
  final fat = offsetOf(0);
  for (var i = 0; i < size ~/ 4; i++) {
    _u32(file, fat + i * 4, _free);
  }
  _u32(file, fat, _fatSect);
  for (var i = 0; i < dirSectors; i++) {
    final sector = dirStart + i;
    final last = i == dirSectors - 1;
    _u32(file, fat + sector * 4, last ? (loop ? dirStart : _end) : sector + 1);
  }
  // Siblings chained by their right link (a tree with no left branch).
  final children = <int, List<int>>{};
  var parent = 0;
  for (var i = 1; i < all.length; i++) {
    final (name, type) = all[i];
    final under = inside.contains(name) ? parent : 0;
    (children[under] ??= []).add(i);
    if (type == 1) {
      parent = i;
    }
  }
  int right(int i) {
    for (final siblings in children.values) {
      final at = siblings.indexOf(i);
      if (at >= 0 && at + 1 < siblings.length) {
        return siblings[at + 1];
      }
    }
    return _free;
  }

  int left(int i) {
    for (final siblings in children.values) {
      final at = siblings.indexOf(i);
      if (at > 0) {
        return siblings[at - 1];
      }
    }
    return _free;
  }

  for (var i = 0; i < all.length; i++) {
    final (name, type) = all[i];
    final at = offsetOf(dirStart) + i * 128;
    for (var c = 0; c < name.length; c++) {
      _u16(file, at + c * 2, name.codeUnitAt(c));
    }
    _u16(file, at + 64, (name.length + 1) * 2);
    file[at + 66] = type;
    _u32(file, at + 68, leftLinks ? left(i) : _free);
    _u32(file, at + 72, leftLinks ? _free : right(i));
    final first = leftLinks ? children[i]?.last : children[i]?.first;
    _u32(file, at + 76, first ?? _free);
    _u32(file, at + 116, _end);
  }
  return file;
}

UploadedFile _upload(List<int> bytes, [String name = 'upload.xls']) =>
    UploadedFile.fromBytes(bytes, name: name);

/// Core `mimes` detection of OLE2 compound files: a legacy `.xls` is
/// `application/vnd.ms-excel` (guessed extension `xls`), as libmagic and
/// so Laravel's `mimes:xls` see it; never a file that is not OLE2.
void main() {
  test('an .xls is application/vnd.ms-excel, and mimes:xls takes it', () async {
    for (final name in ['Workbook', 'Book', 'WORKBOOK']) {
      final file = _upload(_cfb([('\u0005SummaryInformation', 2), (name, 2)]));
      expect(file.mimeType, 'application/vnd.ms-excel', reason: name);
      expect(file.extension, 'xls');
    }
    final xls = _upload(_cfb([('Workbook', 2)]));
    expect(
      await Validator({'f': xls}, const {'f': 'mimes:xls'}).passes(),
      isTrue,
    );
    expect(
      await Validator(
        {'f': xls},
        const {'f': 'mimetypes:application/vnd.ms-excel'},
      ).passes(),
      isTrue,
    );
    expect(
      await Validator({'f': xls}, const {'f': 'mimes:xlsx,csv,txt'}).fails(),
      isTrue,
    );
  });

  test('the other Office files and an encrypted package, by their first '
      'stream that says', () {
    expect(_upload(_cfb([('WordDocument', 2)])).mimeType, 'application/msword');
    expect(_upload(_cfb([('WordDocument', 2)])).extension, 'doc');
    expect(_upload(_cfb([('PowerPoint Document', 2)])).extension, 'ppt');
    // A root whose children hang by their left links.
    expect(
      _upload(
        _cfb([('Contents', 2), ('Workbook', 2), ('Other', 2)], leftLinks: true),
      ).mimeType,
      'application/vnd.ms-excel',
    );
    expect(
      _upload(_cfb([('PowerPoint Document', 2)])).mimeType,
      'application/vnd.ms-powerpoint',
    );
    expect(
      _upload(_cfb([('EncryptionInfo', 2), ('EncryptedPackage', 2)])).mimeType,
      'application/encrypted',
    );
    // A document with a workbook embedded in it is the document: the
    // workbook's stream is in a storage, not at the root.
    expect(
      _upload(
        _cfb(
          [('WordDocument', 2), ('_1234', 1), ('Workbook', 2)],
          inside: {'Workbook'},
        ),
      ).mimeType,
      'application/msword',
    );
    final embedded = _upload(
      _cfb(
        [('Contents', 2), ('_1234', 1), ('Workbook', 2)],
        inside: {'Workbook'},
      ),
    );
    expect(embedded.mimeType, 'application/x-ole-storage');
  });

  test('never an .xls without a Workbook or Book stream', () async {
    for (final entries in [
      [('Contents', 2)],
      // Names compared whole, and a storage of the name is not the stream.
      [('MyWorkbook', 2), ('Bookmarks', 2)],
      [('Workbook', 1)],
      <(String, int)>[],
    ]) {
      final file = _upload(_cfb(entries));
      expect(file.mimeType, 'application/x-ole-storage', reason: '$entries');
      expect(
        await Validator({'f': file}, const {'f': 'mimes:xls'}).fails(),
        isTrue,
      );
    }
    // Not an OLE2 file, whatever it says or is called.
    final text = _upload('Workbook\nBook\n'.codeUnits);
    expect(text.mimeType, 'text/plain');
    expect(
      await Validator({'f': text}, const {'f': 'mimes:xls'}).fails(),
      isTrue,
    );
    // The signature alone, or a header cut short.
    final signature = _cfb([('Workbook', 2)]).sublist(0, 8);
    expect(_upload(signature).mimeType, 'application/x-ole-storage');
    final cut = _cfb([('Workbook', 2)]).sublist(0, 1024);
    expect(_upload(cut).mimeType, 'application/x-ole-storage');
    // Cut inside the directory's sector.
    final inside = _cfb([('Workbook', 2)]).sublist(0, 1100);
    expect(_upload(inside).mimeType, 'application/x-ole-storage');
  });

  test('a directory past the first 64 KiB is read from the file', () async {
    // Version 4: the directory starts at 22 x 4096 bytes.
    final bytes = _cfb([('Workbook', 2)], shift: 12, padding: 20);
    expect(bytes.length, greaterThan(UploadedFile.headerLength));
    expect(_upload(bytes).mimeType, 'application/vnd.ms-excel');

    final dir = Directory.systemTemp.createTempSync('ole2_mime');
    addTearDown(() => dir.deleteSync(recursive: true));
    final path = '${dir.path}/upload';
    File(path).writeAsBytesSync(bytes);
    final streamed = UploadedFile.temporary(
      path: path,
      clientName: 'report.xls',
      clientMimeType: 'application/octet-stream',
      size: bytes.length,
      header: bytes.sublist(0, UploadedFile.headerLength),
    );
    expect(streamed.mimeType, 'application/vnd.ms-excel');
    // The header alone cannot tell.
    expect(
      detectMimeType(bytes.sublist(0, UploadedFile.headerLength)),
      'application/x-ole-storage',
    );
  });

  test('hostile files end the walk: a looping chain, an unknown sector '
      'size, a directory past the end', () {
    final looping = _cfb([
      for (var i = 0; i < 9; i++) ('Stream$i', 2),
    ], loop: true);
    expect(_upload(looping).mimeType, 'application/x-ole-storage');
    final loopingXls = _cfb([
      for (var i = 0; i < 9; i++) ('Stream$i', 2),
      ('Workbook', 2),
    ], loop: true);
    expect(_upload(loopingXls).mimeType, 'application/vnd.ms-excel');

    // Sibling links that loop, or point past the directory.
    final cyclic = _cfb([('Contents', 2), ('Workbook', 2)]);
    _u32(cyclic, 512 + 512 + 2 * 128 + 72, 1);
    _u32(cyclic, 512 + 512 + 1 * 128 + 68, 0x7FFFFFFF);
    expect(_upload(cyclic).mimeType, 'application/vnd.ms-excel');

    for (final shift in [1, 7, 10, 20]) {
      final shifted = _cfb([('Workbook', 2)]);
      _u16(shifted, 30, shift);
      expect(_upload(shifted).mimeType, 'application/x-ole-storage');
    }

    final away = _cfb([('Workbook', 2)]);
    _u32(away, 48, 0x00FFFFFF);
    expect(_upload(away).mimeType, 'application/x-ole-storage');

    // A DIFAT that names itself as its next sector.
    final difat = _cfb([('Workbook', 2)], padding: 1);
    _u32(difat, 68, 1);
    _u32(difat, 512 + 512 + 508, 1);
    expect(_upload(difat).mimeType, 'application/vnd.ms-excel');
  });

  test('a directory whose chain goes on through a FAT sector only the '
      'DIFAT lists', () {
    // Version 3, 512-byte sectors: sector 0 is the first FAT sector,
    // sector 1 the DIFAT, sector 2 the 110th FAT sector (index 109, for
    // sectors 13952 to 14079), and the directory 13952 and 13953.
    const first = 109 * 128;
    final file = Uint8List(512 + (first + 2) * 512);
    file.setAll(0, const [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]);
    _u16(file, 24, 0x3E);
    _u16(file, 26, 3);
    _u16(file, 28, 0xFFFE);
    _u16(file, 30, 9);
    _u16(file, 32, 6);
    _u32(file, 44, 2);
    _u32(file, 48, first);
    _u32(file, 56, 4096);
    _u32(file, 60, _end);
    _u32(file, 68, 1);
    _u32(file, 72, 1);
    _u32(file, 76, 0);
    for (var i = 1; i < 109; i++) {
      _u32(file, 76 + i * 4, _free);
    }
    int offsetOf(int sector) => 512 + sector * 512;
    for (var i = 0; i < 128; i++) {
      _u32(file, offsetOf(0) + i * 4, _free);
      _u32(file, offsetOf(1) + i * 4, _free);
      _u32(file, offsetOf(2) + i * 4, _free);
    }
    _u32(file, offsetOf(0), _fatSect);
    _u32(file, offsetOf(0) + 4, 0xFFFFFFFC); // the DIFAT's sector
    _u32(file, offsetOf(0) + 8, _fatSect);
    _u32(file, offsetOf(1), 2); // FAT sector 109 is sector 2
    _u32(file, offsetOf(1) + 508, _end);
    _u32(file, offsetOf(2), first + 1);
    _u32(file, offsetOf(2) + 4, _end);
    // Root, three streams in the first directory sector, the workbook in
    // the second, chained by right links.
    final names = ['Root Entry', 'A', 'B', 'C', 'Workbook'];
    for (var i = 0; i < names.length; i++) {
      final at = offsetOf(first) + i * 128;
      for (var c = 0; c < names[i].length; c++) {
        _u16(file, at + c * 2, names[i].codeUnitAt(c));
      }
      _u16(file, at + 64, (names[i].length + 1) * 2);
      file[at + 66] = i == 0 ? 5 : 2;
      _u32(file, at + 68, _free);
      _u32(file, at + 72, i == 0 || i == 4 ? _free : i + 1);
      _u32(file, at + 76, i == 0 ? 1 : _free);
    }
    expect(_upload(file).mimeType, 'application/vnd.ms-excel');
  });
}
