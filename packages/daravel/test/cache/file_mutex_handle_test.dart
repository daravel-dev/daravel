import 'dart:io';

import 'package:daravel/src/foundation/file_mutex.dart';
import 'package:test/test.dart';

/// The mutex of Windows, by what the system answers when a lock is asked for.
void main() {
  const soon = Duration(milliseconds: 50);

  test('a byte that another handle has locked is held', () async {
    final lock = HandleMutex(_Handle(33)); // ERROR_LOCK_VIOLATION
    expect(await lock.tryLock(), isFalse);
    expect(await lock.lock(soon), isFalse);
    expect(await lock.lockShared(soon), isFalse);
    expect(await lock.lockAlone(soon), isFalse);
    await lock.close();
  });

  for (final (name, code) in [
    ('ERROR_INVALID_FUNCTION', 1),
    ('ERROR_ACCESS_DENIED', 5),
    ('ERROR_NOT_SUPPORTED', 50),
  ]) {
    test('$name is no lock at all', () async {
      final lock = HandleMutex(_Handle(code));
      for (final take in [
        lock.tryLock,
        () => lock.lock(soon),
        () => lock.lockShared(soon),
        () => lock.lockAlone(soon),
      ]) {
        await expectLater(take(), throwsA(isA<FileSystemException>()));
      }
      await lock.close();
    });
  }

  group('one that wanted it alone', () {
    late Directory temp;
    late FileMutex one;
    late FileMutex two;

    setUp(() async {
      temp = Directory.systemTemp.createTempSync('daravel_mutex');
      final file = File('${temp.path}/lock');
      one = await FileMutex.open(file);
      two = await FileMutex.open(file);
    });
    tearDown(() async {
      await one.close();
      await two.close();
      temp.deleteSync(recursive: true);
    });

    test('and gave up keeps nobody out', () async {
      expect(await one.lockShared(soon), isTrue);
      expect(await two.lockAlone(soon), isFalse);
      await one.unlock();
      expect(await one.lockShared(soon), isTrue);
    });

    test('and gave it back keeps nobody out', () async {
      expect(await two.lockAlone(soon), isTrue);
      expect(await one.lockShared(soon), isFalse);
      await two.unlock();
      expect(await one.lockShared(soon), isTrue);
    });
  });

  test('a second close closes nothing', () async {
    final temp = Directory.systemTemp.createTempSync('daravel_mutex');
    addTearDown(() => temp.deleteSync(recursive: true));
    final mutex = await FileMutex.open(File('${temp.path}/lock'));
    await mutex.close();
    // On Linux and macOS it gets the number that the mutex had.
    final other = await File('${temp.path}/other').open(mode: FileMode.write);
    await mutex.close();
    await other.writeString('there');
    await other.close();
    expect(File('${temp.path}/other').readAsStringSync(), 'there');
  });
}

/// A file whose locks are all refused with [code].
final class _Handle implements RandomAccessFile {
  _Handle(this.code);

  final int code;

  @override
  Future<RandomAccessFile> lock([
    FileLock mode = FileLock.exclusive,
    int start = 0,
    int end = -1,
  ]) async => throw FileSystemException('lock failed', 'f', OSError('', code));

  @override
  Future<RandomAccessFile> unlock([int start = 0, int end = -1]) async =>
      throw const FileSystemException('unlock failed', 'f', OSError('', 158));

  @override
  Future<void> close() async {}

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
