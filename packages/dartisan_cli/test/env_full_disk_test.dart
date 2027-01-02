import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:args/command_runner.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// The commands that write an `.env` or its like, on a disk without room for
/// what they write: nobody has a copy of what was in the file.
void main() {
  late Directory root;
  const key = 'base64:AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=';

  File file(String name) => File(p.join(root.path, name));

  setUp(() {
    root = Directory.systemTemp.createTempSync('dartisan_env_full');
    Directory(p.join(root.path, 'bootstrap')).createSync();
    file('pubspec.yaml').writeAsStringSync('name: demo\n');
  });
  tearDown(() => root.deleteSync(recursive: true));

  /// Runs a command on a disk where no file gets longer than [room] bytes.
  /// With [failing] no byte of a file can be written over either, but for the
  /// write after that one.
  Future<int?> run(
    List<String> args, {
    int room = 1 << 20,
    bool failing = false,
  }) {
    _FullHandle.failsOver = failing;
    final runner = CommandRunner<int>('dartisan', 'test')
      ..addCommand(KeyGenerateCommand())
      ..addCommand(EnvEncryptCommand(root: root.path))
      ..addCommand(EnvDecryptCommand(root: root.path));
    final outside = Zone.current;
    return IOOverrides.runZoned(
      () => runner.run(args),
      getCurrentDirectory: () => root,
      createFile: (path) => _FullFile(outside.run(() => File(path)), room),
    );
  }

  final isFull = throwsA(isA<FileSystemException>());

  test('key:generate leaves the .env as it was', () async {
    const before = 'APP_KEY=\nDB_PASSWORD=secret\n';
    file('.env').writeAsStringSync(before);
    await expectLater(run(['key:generate'], room: 40), isFull);
    expect(file('.env').readAsStringSync(), before);

    expect(await run(['key:generate']), 0);
    expect(
      file('.env').readAsStringSync(),
      matches(r'^APP_KEY=base64:\S{44}\nDB_PASSWORD=secret\n$'),
    );
  });

  test('a failure in the middle of it puts the .env back, and names '
      'it', () async {
    const before = 'APP_KEY=\nDB_PASSWORD=secret\n';
    file('.env').writeAsStringSync(before);
    await expectLater(
      run(['key:generate'], failing: true),
      throwsA(
        isA<FileSystemException>()
            .having((e) => e.path, 'path', file('.env').path)
            .having((e) => e.message, 'message', contains('as it was')),
      ),
    );
    expect(file('.env').readAsStringSync(), before);
  });

  test('a failure in the middle of it leaves no new file', () async {
    file('.env').writeAsStringSync('A=1\n');
    await expectLater(
      run(['env:encrypt', '--key=$key'], failing: true),
      isFull,
    );
    expect(file('.env.encrypted').existsSync(), isFalse);
  });

  test('key:generate leaves no .env without a key where there was '
      'none', () async {
    const example = 'APP_KEY=\nDB_CONNECTION=sqlite\n';
    file('.env.example').writeAsStringSync(example);
    await expectLater(run(['key:generate'], room: example.length + 9), isFull);
    expect(file('.env').existsSync(), isFalse);

    expect(await run(['key:generate']), 0);
    expect(
      file('.env').readAsStringSync(),
      matches(r'^APP_KEY=base64:\S{44}\nDB_CONNECTION=sqlite\n$'),
    );
  });

  test('key:generate makes no .env of a part of the example', () async {
    const example = 'APP_KEY=\nDB_CONNECTION=sqlite\n';
    file('.env.example').writeAsStringSync(example);
    await expectLater(run(['key:generate'], room: 10), isFull);
    expect(file('.env').existsSync(), isFalse);
  });

  test('env:encrypt --force leaves the encrypted file as it was', () async {
    file('.env').writeAsStringSync('A=1\n');
    await run(['env:encrypt', '--key=$key']);
    final before = file('.env.encrypted').readAsStringSync();
    file('.env').writeAsStringSync('A=${'1' * 400}\n');
    await expectLater(
      run([
        'env:encrypt',
        '--key=$key',
        '--force',
        '--prune',
      ], room: before.length + 9),
      isFull,
    );
    expect(file('.env.encrypted').readAsStringSync(), before);
    expect(file('.env').existsSync(), isTrue);
  });

  test('env:encrypt leaves no encrypted file where there was none', () async {
    file('.env').writeAsStringSync('A=1\n');
    await expectLater(run(['env:encrypt', '--key=$key'], room: 9), isFull);
    expect(file('.env.encrypted').existsSync(), isFalse);
  });

  test('env:decrypt --force leaves the .env as it was', () async {
    file('.env').writeAsStringSync('A=${'1' * 400}\n');
    await run(['env:encrypt', '--key=$key']);
    file('.env').writeAsStringSync('B=mine\n');
    await expectLater(
      run(['env:decrypt', '--key=$key', '--force'], room: 50),
      isFull,
    );
    expect(file('.env').readAsStringSync(), 'B=mine\n');

    // With room, also over a longer one.
    file('.env').writeAsStringSync('B=${'2' * 900}\n');
    expect(await run(['env:decrypt', '--key=$key', '--force']), 0);
    expect(file('.env').readAsStringSync(), 'A=${'1' * 400}\n');
  });
}

/// A file that takes no byte behind the first [_room] ones.
final class _FullFile implements File {
  _FullFile(this._file, this._room);

  final File _file;
  final int _room;

  @override
  String get path => _file.path;

  @override
  bool existsSync() => _file.existsSync();

  @override
  void deleteSync({bool recursive = false}) =>
      _file.deleteSync(recursive: recursive);

  @override
  String readAsStringSync({Encoding encoding = utf8}) =>
      _file.readAsStringSync(encoding: encoding);

  @override
  void writeAsStringSync(
    String contents, {
    FileMode mode = FileMode.write,
    Encoding encoding = utf8,
    bool flush = false,
  }) {
    final open = openSync(mode: mode);
    try {
      open.writeFromSync(encoding.encode(contents));
    } finally {
      open.closeSync();
    }
  }

  @override
  RandomAccessFile openSync({FileMode mode = FileMode.read}) =>
      _FullHandle(_file.openSync(mode: mode), _room);

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _FullHandle implements RandomAccessFile {
  _FullHandle(this._handle, this._room);

  final RandomAccessFile _handle;
  final int _room;

  /// Whether the next write at the start of a file fails half way.
  static bool failsOver = false;

  @override
  int lengthSync() => _handle.lengthSync();

  @override
  Uint8List readSync(int count) => _handle.readSync(count);

  @override
  void setPositionSync(int position) => _handle.setPositionSync(position);

  @override
  void truncateSync(int length) => _handle.truncateSync(length);

  @override
  void flushSync() => _handle.flushSync();

  @override
  void closeSync() => _handle.closeSync();

  @override
  void writeFromSync(List<int> buffer, [int start = 0, int? end]) {
    if (failsOver && _handle.positionSync() == 0 && _handle.lengthSync() > 0) {
      failsOver = false;
      _handle.writeFromSync(buffer, 0, buffer.length ~/ 2);
      throw const FileSystemException('disk full');
    }
    final free = _room - _handle.positionSync();
    if (buffer.length <= free) {
      _handle.writeFromSync(buffer);
      return;
    }
    _handle.writeFromSync(buffer, 0, free < 0 ? 0 : free);
    throw FileSystemException('disk full', _handle.path);
  }

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
