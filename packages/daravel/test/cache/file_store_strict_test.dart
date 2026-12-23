import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// A file that is there and cannot be read is a miss for `get`, an error
/// for a strict read, and no reason for `replace` to say it is gone.
void main() {
  test(
    'FileStore.getStrict tells an unreadable file from a missing one',
    () async {
      final dir = Directory.systemTemp.createTempSync('daravel_strict');
      addTearDown(() => dir.deleteSync(recursive: true));
      final store = FileStore(dir.path, pruneInterval: null);
      await store.put('a', 1);
      expect(await store.getStrict('a'), 1);
      expect(await store.getStrict('b'), isNull);
      expect(await store.manyStrict(['a', 'b']), {'a': 1, 'b': null});
      await store.put('old', 1, ttl: const Duration(milliseconds: -1));
      expect(await store.getStrict('old'), isNull);

      final file = dir
          .listSync(recursive: true)
          .whereType<File>()
          .firstWhere((f) => f.readAsStringSync().contains('"v":1'));
      file.writeAsStringSync('{"v":');
      final damaged = throwsA(isA<DamagedCacheEntryException>());
      await expectLater(store.getStrict('a'), damaged);
      file.writeAsBytesSync([0xff, 0xfe]);
      await expectLater(store.getStrict('a'), damaged, reason: 'not text');

      // For root too, whom permissions do not stop.
      file.deleteSync();
      Directory(file.path).createSync();
      expect(await store.get('a'), isNull);
      await expectLater(
        store.getStrict('a'),
        throwsA(isA<FileSystemException>()),
      );
      await expectLater(
        store.replace('a', 2),
        throwsA(isA<FileSystemException>()),
      );
    },
  );
}
