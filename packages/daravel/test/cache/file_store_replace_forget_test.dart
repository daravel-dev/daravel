import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/temp_directory.dart';
import 'fixtures/file_store_replacer.dart';

/// `replace` and `forget` of one key come one after the other, whoever calls
/// them: a key that was forgotten is not there afterwards.
void main() {
  late Directory temp;
  late String cache;
  late FileStore store;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('daravel_replace_forget_');
    cache = p.join(temp.path, 'cache');
    store = FileStore(cache, pruneInterval: null);
    for (var i = 0; i < keys; i++) {
      await store.put('k$i', 'old');
    }
  });

  tearDown(() => deleteTempDirectory(temp));

  Future<void> expectForgotten() async {
    final there = await store.many([for (var i = 0; i < keys; i++) 'k$i']);
    expect(there.values, everyElement(isNull), reason: '$there');
    expect(
      [
        for (final entity in Directory(cache).listSync(recursive: true))
          if (entity is File) p.relative(entity.path, from: cache),
      ],
      everyElement(
        matches(RegExp(r'^mutex[/\\](forget|[0-3][0-9a-f]{2})\.lock$')),
      ),
      reason: 'lock files for all keys, and none of a key',
    );
  }

  test('in one isolate, through two stores or one', () async {
    final other = FileStore(cache, pruneInterval: null);
    addTearDown(pause());
    for (var i = 0; i < keys; i++) {
      final replaced = store.replace('k$i', 'late');
      await Future<void>.delayed(const Duration(milliseconds: 2));
      final forgotten = (i.isEven ? store : other).forget('k$i');
      expect(await forgotten, isTrue, reason: 'k$i');
      await replaced;
      expect(await store.get('k$i'), isNull, reason: 'k$i');
    }
    await expectForgotten();
  });

  test('in two isolates', () async {
    final path = cache;
    final start = DateTime.now().add(const Duration(seconds: 1));
    final [_, forgotten] = await Future.wait([
      Isolate.run(() => replaceAll(path, start)),
      Isolate.run(() => forgetAll(path, start)),
    ]);
    expect(forgotten, keys);
    await expectForgotten();
  }, timeout: const Timeout(Duration(minutes: 2)));

  group('in two processes', () {
    late String kernel;

    setUp(() async {
      kernel = p.join(temp.path, 'replacer.dill');
      final compiled = await Process.run(Platform.resolvedExecutable, [
        'compile',
        'kernel',
        p.join('test', 'cache', 'fixtures', 'file_store_replacer.dart'),
        '-o',
        kernel,
      ]);
      expect(compiled.exitCode, 0, reason: '${compiled.stderr}');
    });

    test('at the same moments', () async {
      final start = DateTime.now().add(const Duration(seconds: 3));
      final [_, forgotten] = await Future.wait([
        for (final what in ['replace', 'forget'])
          Process.run(Platform.resolvedExecutable, [
            kernel,
            what,
            cache,
            '${start.microsecondsSinceEpoch}',
          ]),
      ]);
      expect(forgotten.exitCode, 0, reason: '${forgotten.stderr}');
      expect(int.parse('${forgotten.stdout}'.trim()), keys);
      await expectForgotten();
    });

    test('one that is killed before its write keeps nobody waiting', () async {
      final holder = await Process.start(Platform.resolvedExecutable, [
        kernel,
        'hold',
        cache,
        '0',
      ]);
      addTearDown(holder.kill);
      expect(
        await holder.stdout
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .first
            .timeout(const Duration(minutes: 3)),
        'writing',
      );
      var done = false;
      final forgotten = store.forget('k0').whenComplete(() => done = true);
      // Another key has a turn of its own.
      expect(
        await store.forget('k1').timeout(const Duration(seconds: 5)),
        isTrue,
      );
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(done, isFalse);
      holder.kill(ProcessSignal.sigkill);
      expect(await forgotten.timeout(const Duration(seconds: 5)), isTrue);
      expect(await store.get('k0'), isNull);
    });
  }, timeout: const Timeout(Duration(minutes: 4)));

  test('a replace that waits for a forget finds nothing', () async {
    addTearDown(pause());
    final forgotten = store.forget('k0');
    await Future<void>.delayed(const Duration(milliseconds: 5));
    expect(await store.replace('k0', 'late'), isFalse);
    expect(await forgotten, isTrue);
    expect(await store.get('k0'), isNull);
  });

  group('a write that fails is told to every request it was for, and '
      'gives the turn up', () {
    for (final (name, call) in [
      ('put', (FileStore store) => store.put('k0', 'late')),
      ('replace', (FileStore store) => store.replace('k0', 'late')),
    ]) {
      test(name, () async {
        final rename = FileStore.debugRenameFile;
        addTearDown(() => FileStore.debugRenameFile = rename);
        final writing = Completer<void>();
        final both = Completer<void>();
        FileStore.debugRenameFile = (file, path) async {
          if (!writing.isCompleted) {
            writing.complete();
          }
          await both.future;
          throw const FileSystemException('no room');
        };

        final uncaught = <Object>[];
        // Each in an error zone of its own, as every request is.
        Future<Object?> request(Future<void> Function() body) {
          final told = Completer<Object?>();
          runZonedGuarded(
            () => body().then(
              (_) => told.complete(null),
              onError: (Object error) => told.complete(error),
            ),
            (error, _) => uncaught.add(error),
          );
          return told.future.timeout(const Duration(seconds: 10));
        }

        final first = request(() => store.put('k0', 'new'));
        await writing.future;
        // It waits for the write of the first one.
        final second = request(() => call(store));
        await Future<void>.delayed(const Duration(milliseconds: 50));
        both.complete();
        expect(await first, isA<FileSystemException>());
        expect(await second, isA<FileSystemException>());

        FileStore.debugRenameFile = rename;
        expect(
          await store.forget('k0').timeout(const Duration(seconds: 10)),
          isTrue,
        );
        expect(await store.get('k0'), isNull);
        expect(uncaught, isEmpty);
      });
    }
  });

  test('a replace of a missing key makes no file', () async {
    final empty = Directory(p.join(temp.path, 'empty'));
    final none = FileStore(empty.path, pruneInterval: null);
    expect(await none.replace('k', 1), isFalse);
    expect(await none.forget('k'), isFalse);
    expect(empty.existsSync(), isFalse);
  });
}
