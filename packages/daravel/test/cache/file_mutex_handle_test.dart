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
