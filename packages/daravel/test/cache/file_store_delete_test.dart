import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// On Windows a file that another handle has open cannot be deleted for
/// that moment (`ERROR_SHARING_VIOLATION`, 32, or `ERROR_ACCESS_DENIED`,
/// 5): a `forget` that met a concurrent read was taken for "already gone",
/// so it answered true and the entry stayed. Horizon's timeout mark,
/// polled by a reader while its worker forgot it, stayed for its whole
/// time to live (#617).
void main() {
  late Directory dir;
  late FileStore store;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('file_store_delete');
    store = FileStore(p.join(dir.path, 'cache'), pruneInterval: null);
    FileStore.debugTreatAsWindows = true;
  });
  tearDown(() {
    FileStore.debugDeleteFile = (file) => file.delete();
    FileStore.debugTreatAsWindows = false;
    dir.deleteSync(recursive: true);
  });

  FileSystemException busy(File file, int code) => FileSystemException(
    'Deletion failed',
    file.path,
    OSError('The process cannot access the file', code),
  );

  for (final code in [32, 5]) {
    test('a forget that meets a file busy for a moment ($code) waits for it '
        'and removes the entry', () async {
      await store.put('mark', 'v', ttl: const Duration(minutes: 1));
      var failures = 3;
      FileStore.debugDeleteFile = (file) async {
        if (failures-- > 0) {
          throw busy(file, code);
        }
        await file.delete();
      };
      expect(await store.forget('mark'), isTrue);
      expect(failures, lessThan(0), reason: 'deleted after the busy ones');
      expect(await store.get('mark'), isNull);
    });
  }

  test('a file busy past the wait is an error, not "already gone"', () async {
    await store.put('mark', 'v', ttl: const Duration(minutes: 1));
    FileStore.debugDeleteFile = (file) async => throw busy(file, 32);
    await expectLater(
      store.forget('mark'),
      throwsA(isA<FileSystemException>()),
    );
    FileStore.debugDeleteFile = (file) => file.delete();
    expect(await store.get('mark'), 'v', reason: 'it is still there');
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('a file already gone is still not an error', () async {
    await store.put('mark', 'v', ttl: const Duration(minutes: 1));
    FileStore.debugDeleteFile = (file) async {
      await file.delete();
      throw PathNotFoundException(file.path, const OSError('gone', 2));
    };
    // Another call deleted it, and that one answers true.
    expect(await store.forget('mark'), isFalse);
    expect(await store.get('mark'), isNull);
  });

  test('other systems do not wait on those codes (5 and 32 mean other '
      'things there)', () async {
    FileStore.debugTreatAsWindows = false;
    if (Platform.isWindows) {
      markTestSkipped('this is Windows');
      return;
    }
    await store.put('mark', 'v', ttl: const Duration(minutes: 1));
    var calls = 0;
    FileStore.debugDeleteFile = (file) async {
      calls++;
      throw busy(file, 32);
    };
    await expectLater(
      store.forget('mark'),
      throwsA(isA<FileSystemException>()),
    );
    expect(calls, 1);
  });
}
