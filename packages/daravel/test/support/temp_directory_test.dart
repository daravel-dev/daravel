import 'dart:io';

import 'package:test/test.dart';

import 'temp_directory.dart';

/// The test helper that deletes a temporary directory in a teardown, and
/// tries again while Windows still holds a file of it (#742).
void main() {
  late Directory dir;
  late List<Duration> waits;
  late List<String> notes;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('daravel_temp_directory');
    File('${dir.path}/a.txt').writeAsStringSync('a');
    Directory('${dir.path}/b').createSync();
    File('${dir.path}/b/c.txt').writeAsStringSync('c');
    waits = [];
    notes = [];
  });
  tearDown(() {
    if (dir.existsSync()) {
      dir.deleteSync(recursive: true);
    }
  });

  Future<void> wait(Duration duration) async => waits.add(duration);

  /// A delete that throws errno [code] [times] times, then deletes.
  void Function(Directory) heldFor(int times, {int code = 32}) {
    var calls = 0;
    return (directory) {
      if (++calls <= times) {
        throw FileSystemException(
          'Deletion failed',
          directory.path,
          OSError('in use', code),
        );
      }
      directory.deleteSync(recursive: true);
    };
  }

  test('it deletes the directory and what is in it', () async {
    await deleteTempDirectory(dir);
    expect(dir.existsSync(), isFalse);
  });

  test('a directory that is gone already is no error', () async {
    dir.deleteSync(recursive: true);
    await deleteTempDirectory(dir);
    expect(dir.existsSync(), isFalse);
  });

  test(
    'on Windows, errno 32 twice: it waits 50 ms, 100 ms, then deletes',
    () async {
      await deleteTempDirectory(
        dir,
        delete: heldFor(2),
        isWindows: true,
        wait: wait,
        note: notes.add,
      );
      expect(dir.existsSync(), isFalse);
      expect(waits, const [
        Duration(milliseconds: 50),
        Duration(milliseconds: 100),
      ]);
      expect(notes, isEmpty);
    },
  );

  test('on Windows, errno 5 is tried again as well', () async {
    await deleteTempDirectory(
      dir,
      delete: heldFor(1, code: 5),
      isWindows: true,
      wait: wait,
      note: notes.add,
    );
    expect(dir.existsSync(), isFalse);
    expect(waits, const [Duration(milliseconds: 50)]);
  });

  test('on Windows, errno 145 twice (a file pending delete keeps its '
      'directory non-empty): it waits, then deletes', () async {
    await deleteTempDirectory(
      dir,
      delete: heldFor(2, code: 145),
      isWindows: true,
      wait: wait,
      note: notes.add,
    );
    expect(dir.existsSync(), isFalse);
    expect(waits, const [
      Duration(milliseconds: 50),
      Duration(milliseconds: 100),
    ]);
    expect(notes, isEmpty);
  });

  test('still held after the last try: it stays, one line names it, '
      'and the teardown does not throw', () async {
    var calls = 0;
    await deleteTempDirectory(
      dir,
      delete: (directory) {
        calls++;
        heldFor(1)(directory);
      },
      isWindows: true,
      wait: wait,
      note: notes.add,
    );
    expect(dir.existsSync(), isTrue);
    expect(calls, 8);
    expect(waits, [
      for (final ms in [50, 100, 200, 400, 800, 1600, 3200])
        Duration(milliseconds: ms),
    ]);
    expect(notes, hasLength(1));
    expect(notes.single, contains(dir.path));
  });

  test('another errno on Windows is thrown at once', () async {
    await expectLater(
      deleteTempDirectory(
        dir,
        delete: heldFor(1, code: 3),
        isWindows: true,
        wait: wait,
        note: notes.add,
      ),
      throwsA(isA<FileSystemException>()),
    );
    expect(waits, isEmpty);
    expect(notes, isEmpty);
  });

  test('errno 32 off Windows is thrown at once', () async {
    await expectLater(
      deleteTempDirectory(
        dir,
        delete: heldFor(1),
        isWindows: false,
        wait: wait,
        note: notes.add,
      ),
      throwsA(isA<FileSystemException>()),
    );
    expect(waits, isEmpty);
    expect(notes, isEmpty);
  });
}
