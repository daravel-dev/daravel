@OnPlatform({'windows': Skip('links need rights on Windows')})
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// A file that is there and cannot be read (no file descriptor left, a share
/// that is gone) is not a missing one for whoever counts with it: the count
/// would start over, and a limit with it (#1041).
void main() {
  late Directory base;
  late FileStore store;

  setUp(() {
    base = Directory.systemTemp.createTempSync('daravel_file_counter');
    store = FileStore(base.path);
  });
  tearDown(() => base.deleteSync(recursive: true));

  /// Makes the entry of [key] one that opens with an error, for root too.
  File spoil(String key) {
    final hash = crypto.sha1.convert(utf8.encode(key)).toString();
    final path = p.join(base.path, hash.substring(0, 2), '$hash.json');
    if (File(path).existsSync()) {
      File(path).renameSync('$path.kept');
    }
    Link(path).createSync(path, recursive: true); // A loop of one link.
    return File(path);
  }

  void repair(File file) {
    Link(file.path).deleteSync();
    File('${file.path}.kept').renameSync(file.path);
  }

  test(
    'increment, add and touch do not replace what they cannot read',
    () async {
      await store.put('hits', 5);
      final file = spoil('hits');
      await expectLater(
        store.increment('hits'),
        throwsA(isA<FileSystemException>()),
      );
      await expectLater(
        store.add('hits', 0),
        throwsA(isA<FileSystemException>()),
      );
      await expectLater(
        store.touch('hits', const Duration(minutes: 1)),
        throwsA(isA<FileSystemException>()),
      );
      repair(file);
      expect(await store.increment('hits'), 6);
    },
  );

  test('a limit does not read as unused', () async {
    final errors = <Object>[];
    final limits = CacheRateLimitStore(() => store, onError: errors.add);
    const minute = Duration(minutes: 1);
    for (var i = 0; i < 2; i++) {
      await limits.attempt('login', 2, minute);
    }
    expect((await limits.attempt('login', 2, minute)).allowed, isFalse);
    final file = spoil('rate_limiter:login');
    await expectLater(
      limits.attempts('login', minute),
      throwsA(isA<FileSystemException>()),
    );
    await expectLater(
      limits.availableIn('login', 2, minute),
      throwsA(isA<FileSystemException>()),
    );
    // As with a Redis that is down: let through uncounted, and told.
    final uncounted = await limits.attempt('login', 2, minute);
    expect(uncounted.degraded, isTrue);
    expect(errors, hasLength(1));

    repair(file);
    expect(await limits.attempts('login', minute), 2);
    expect((await limits.attempt('login', 2, minute)).allowed, isFalse);
  });
}
