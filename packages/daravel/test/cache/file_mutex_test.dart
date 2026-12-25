@TestOn('linux || mac-os')
library;

import 'dart:io';
import 'dart:isolate';

import 'package:daravel/src/foundation/file_mutex.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/temp_directory.dart';

void main() {
  late Directory temp;
  late String path;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('daravel_file_mutex_');
    path = p.join(temp.path, 'mutex');
    File(path).createSync();
  });

  tearDown(() => deleteTempDirectory(temp));

  /// Whether another isolate gets the lock now.
  Future<bool> free() {
    final file = path;
    final command = OpenFileMutex.debugCommand;
    return Isolate.run(() async {
      OpenFileMutex.debugCommand = command;
      final lock = OpenFileMutex.open(file)!;
      final taken = await lock.tryLock();
      await lock.close();
      return taken;
    });
  }

  void excludes() {
    test('one holder at a time, in this isolate and in others', () async {
      final one = OpenFileMutex.open(path)!;
      final two = OpenFileMutex.open(path)!;
      expect(await one.tryLock(), isTrue);
      expect(await two.tryLock(), isFalse);
      await two.close(); // Closing the file elsewhere does not free it.
      expect(await free(), isFalse);
      await one.close();
      expect(await free(), isTrue);
    });
  }

  excludes();

  group('on a system without the command', () {
    final command = OpenFileMutex.debugCommand;
    setUp(() => OpenFileMutex.debugCommand = 0x7ff0);
    tearDown(() => OpenFileMutex.debugCommand = command);
    excludes();
  });

  test('an error of the system is told, not taken for a holder', () async {
    final closed = OpenFileMutex.open(path)!;
    await closed.close();
    await expectLater(
      closed.tryLock(),
      throwsA(
        isA<FileSystemException>().having(
          (error) => error.osError?.errorCode,
          'errno',
          9, // EBADF
        ),
      ),
    );
  });

  group('EACCES', () {
    tearDown(() => OpenFileMutex.debugRefusal = null);
    const refused = 13;

    test('is a refusal when nobody holds the lock', () async {
      final lock = OpenFileMutex.open(path)!;
      addTearDown(lock.close);
      OpenFileMutex.debugRefusal = (_) => refused;
      for (final take in [
        lock.tryLock,
        () => lock.lock(const Duration(seconds: 5)),
        () => lock.lockShared(const Duration(seconds: 5)),
        () => lock.lockAlone(const Duration(seconds: 5)),
      ]) {
        await expectLater(
          take(),
          throwsA(
            isA<FileSystemException>().having(
              (error) => error.osError?.errorCode,
              'errno',
              refused,
            ),
          ),
        );
      }
    });

    test('is a holder when there is one, as on CIFS', () async {
      final held = OpenFileMutex.open(path)!;
      addTearDown(held.close);
      expect(await held.tryLock(), isTrue);
      final lock = OpenFileMutex.open(path)!;
      addTearDown(lock.close);
      OpenFileMutex.debugRefusal = (_) => refused;
      expect(await lock.tryLock(), isFalse);
    });

    test('is a holder that has just left when other bytes can be '
        'locked', () async {
      final lock = OpenFileMutex.open(path)!;
      addTearDown(lock.close);
      OpenFileMutex.debugRefusal = (byte) => byte == 0 ? refused : null;
      expect(await lock.tryLock(), isFalse);
      OpenFileMutex.debugRefusal = null;
      expect(await lock.tryLock(), isTrue);
    });
  });

  test('a file that is not there', () {
    expect(OpenFileMutex.open(p.join(temp.path, 'no', 'file')), isNull);
  });

  test('a killed isolate leaves no lock', () async {
    final held = ReceivePort();
    final exited = ReceivePort();
    final isolate = await Isolate.spawn(_hold, (
      path,
      held.sendPort,
    ), onExit: exited.sendPort);
    await held.first;
    expect(await free(), isFalse);
    isolate.kill(priority: Isolate.immediate);
    await exited.first;
    for (var i = 0; i < 100 && !await free(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(await free(), isTrue);
  });

  test('a child process does not inherit it', () async {
    final lock = OpenFileMutex.open(path)!;
    expect(await lock.tryLock(), isTrue);
    final child = await Process.start('sleep', ['30']);
    addTearDown(child.kill);
    await lock.close();
    expect(await free(), isTrue);
    final again = OpenFileMutex.open(path)!;
    expect(await again.tryLock(), isTrue);
    await again.close();
    if (Platform.isLinux) {
      final files = Directory('/proc/${child.pid}/fd').listSync();
      expect(
        files.whereType<Link>().map((link) => link.targetSync()),
        isNot(contains(path)),
      );
    }
  });
}

/// Holds the lock of a file until it is killed.
Future<void> _hold((String, SendPort) message) async {
  final (path, held) = message;
  final lock = OpenFileMutex.open(path)!;
  held.send(await lock.tryLock());
  await Future<void>.delayed(const Duration(minutes: 5));
  await lock.close();
}
