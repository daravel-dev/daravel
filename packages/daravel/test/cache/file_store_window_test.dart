import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// The file store counts a rate limit in one entry, hits and end together: a
/// process killed at any write leaves none that never ends.
void main() {
  const minute = Duration(minutes: 1);
  final rename = FileStore.debugRenameFile;
  late Directory base;
  late FileStore store;

  setUp(() {
    base = Directory.systemTemp.createTempSync('daravel_file_window');
    store = FileStore(base.path);
    Clock.freeze();
  });
  tearDown(() async {
    FileStore.debugRenameFile = rename;
    Clock.restore();
    // A write a day later starts one, which has files of the directory open.
    await store.pruning;
    base.deleteSync(recursive: true);
  });

  for (var writes = 1; writes <= 4; writes++) {
    test('a process killed after its write $writes, each as slow as the '
        'window: the limit ends all the same', () async {
      var left = writes;
      FileStore.debugRenameFile = (file, path) async {
        if (left-- <= 0) {
          throw FileSystemException('killed', path);
        }
        await rename(file, path);
        Clock.travel(minute);
      };
      await CacheRateLimitStore(() => store).attempt('login', 1, minute);
      FileStore.debugRenameFile = rename;
      Clock.travel(const Duration(days: 1));
      final limits = CacheRateLimitStore(() => store);
      expect(await limits.attempts('login', minute), 0);
      expect((await limits.attempt('login', 1, minute)).allowed, isTrue);
    });
  }

  test('attempts at once, in two stores of one directory: as many as the '
      'limit pass, and none moves the end', () async {
    final other = FileStore(base.path);
    final end = Clock.now().add(minute);
    final results = <RateLimitResult>[
      ...await Future.wait([
        for (var i = 0; i < 20; i++)
          CacheRateLimitStore(() => i.isEven ? store : other)
              .attempt('login', 7, minute),
      ]),
    ];
    expect(results.where((r) => r.allowed), hasLength(7));
    expect(
      {for (final r in results) r.resetAt.millisecondsSinceEpoch},
      {end.millisecondsSinceEpoch},
    );
    Clock.travel(const Duration(seconds: 59));
    final limits = CacheRateLimitStore(() => store);
    expect((await limits.attempt('login', 7, minute)).allowed, isFalse);
    expect(
      await limits.availableIn('login', 7, minute),
      const Duration(seconds: 1),
    );
    Clock.travel(const Duration(seconds: 1));
    expect(await limits.attempts('login', minute), 0);
    expect((await limits.attempt('login', 7, minute)).remaining, 6);
  });
}
