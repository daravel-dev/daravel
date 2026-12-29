import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/foundation/native_memory.dart';
import 'package:test/test.dart';

import '../support/compiled_program.dart';
import '../support/temp_directory.dart';

/// What `mallopt.h` of glibc calls them.
const arenaMax = -8, mmapThreshold = -3, trimThreshold = -1;

void main() {
  group('glibc is asked to give memory back', () {
    late int Function(int, int)? own;
    late Map<int, int> asked;

    setUp(() {
      own = NativeMemory.mallopt;
      asked = {};
      NativeMemory.mallopt = (option, value) {
        asked[option] = value;
        return 1;
      };
    });
    tearDown(() => NativeMemory.mallopt = own);

    void giveBack({
      Map<String, String> environment = const {},
      int processors = 2,
    }) =>
        NativeMemory.giveBack(environment: environment, processors: processors);

    test('what is large at once, and what is free at the end of a heap', () {
      giveBack();
      expect(asked, {
        arenaMax: 4,
        mmapThreshold: 128 << 10,
        trimThreshold: 128 << 10,
      });
    });

    test('with a heap for each processor, 4 at least', () {
      for (final (processors, arenas) in [(1, 4), (4, 4), (5, 5), (48, 48)]) {
        giveBack(processors: processors);
        expect(asked[arenaMax], arenas, reason: '$processors');
      }
    });

    test('but not in what the environment of the process says itself', () {
      const all = {arenaMax, mmapThreshold, trimThreshold};
      for (final (name, value, option) in [
        ('MALLOC_ARENA_MAX', '1', arenaMax),
        ('MALLOC_MMAP_THRESHOLD_', '1000000', mmapThreshold),
        ('MALLOC_TRIM_THRESHOLD_', '1000000', trimThreshold),
        ('GLIBC_TUNABLES', 'glibc.malloc.arena_max=1', arenaMax),
        (
          'GLIBC_TUNABLES',
          'glibc.malloc.check=1:glibc.malloc.mmap_threshold=9999999',
          mmapThreshold,
        ),
        (
          'GLIBC_TUNABLES',
          'glibc.malloc.trim_threshold=1:glibc.rtld.nns=4',
          trimThreshold,
        ),
      ]) {
        asked.clear();
        giveBack(environment: {name: value, 'PATH': '/bin'});
        expect(asked.keys, all.difference({option}), reason: '$name=$value');
      }
    });

    test('and nothing where the C library has no such thing', () {
      NativeMemory.mallopt = null;
      giveBack();
      expect(asked, isEmpty);
    });
  });

  group('a server', () {
    late int Function(int, int)? own;
    late Map<int, int> asked;

    setUp(() {
      own = NativeMemory.mallopt;
      asked = {};
      NativeMemory.mallopt = (option, value) => asked[option] = value;
    });
    tearDown(() => NativeMemory.mallopt = own);

    Future<void> serve(Map<String, String> env) async {
      final base = Directory.systemTemp.createTempSync('daravel_memory_');
      addTearDown(() => deleteTempDirectory(base));
      Application? app;
      final served = Application.serveWith(
        () => app = Application.configure(basePath: base.path).withEnv({
          'APP_KEY': 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=',
          'DB_DATABASE': ':memory:',
          'LOG_CHANNEL': 'null',
          ...env,
        }).create(),
        host: '127.0.0.1',
        port: 0,
        isolates: 1,
      );
      final deadline = DateTime.now().add(const Duration(seconds: 30));
      while (app?.engine?.port == null) {
        if (DateTime.now().isAfter(deadline)) {
          fail('the server did not start');
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(asked.isEmpty, env.isNotEmpty, reason: 'before the first request');
      await app!.shutdown();
      expect(await served, 0);
    }

    test('asks for it when it starts', () => serve(const {}));

    test(
      'leaves glibc as it is with MEMORY_GIVE_BACK=false',
      () => serve(const {'MEMORY_GIVE_BACK': 'false'}),
    );
  });

  test('is found in glibc only', () {
    expect(
      NativeMemory.mallopt,
      Platform.isLinux && !_isMusl() ? isNotNull : isNull,
    );
  });

  test(
    'the memory of large buffers goes back to the system',
    () async {
      if (_isMusl()) {
        return markTestSkipped('musl has no such settings');
      }
      final directory = Directory.systemTemp.createTempSync('daravel_memory_');
      addTearDown(() => deleteTempDirectory(directory));
      final program = await compileProgram(
        'test/support/held_memory.dart',
        directory,
      );
      Future<int> held(List<String> arguments) async {
        final result = await Process.run(Platform.resolvedExecutable, [
          program,
          ...arguments,
        ]);
        expect(result.exitCode, 0, reason: '${result.stderr}');
        return int.parse('${result.stdout}');
      }

      // 200 buffers of 300 KB. Without it they stay, or it proves nothing.
      expect(await held(const []), greaterThan(40));
      expect(await held(const ['give']), lessThan(10));
    },
    testOn: 'linux',
    timeout: const Timeout(Duration(minutes: 4)),
  );
}

bool _isMusl() =>
    Platform.isLinux &&
    File('/proc/self/maps').readAsStringSync().contains('musl');
