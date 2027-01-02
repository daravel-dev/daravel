import 'dart:async';
import 'dart:io';

import 'package:test/test.dart';

import '../chaos/chaos.dart';
import '../chaos/judge.dart';
import '../chaos/services.dart';

void main() {
  final onlyLinux = Platform.isLinux ? null : 'needs bash and /proc';

  Directory folder() {
    final made = Directory.systemTemp.createTempSync('chaos_run');
    addTearDown(() => made.deleteSync(recursive: true));
    return made;
  }

  test('log-full fills no file system that others may use', () {
    ({List<String> chosen, String? leftOut}) on(String wanted, int bytes) =>
        chooseActs(
          wanted,
          const ['swap', 'redis-kill', 'log-full'],
          onRedis: false,
          logBytes: bytes,
        );
    final small = on('all', 64 << 20);
    expect(small.chosen, ['swap', 'log-full']);
    expect(small.leftOut, isNull);
    for (final wanted in ['all', 'log-full,swap']) {
      final large = on(wanted, 256 << 20);
      expect(large.chosen, ['swap']);
      expect(large.leftOut, contains('256 MB'));
    }
    expect(on('swap', 8 << 30).leftOut, isNull);
  });

  test(
    'who fills the log disk deletes its file when it is told to end',
    () async {
      final file = File('${folder().path}/ballast');
      // A limit of 1 MB for a file stands for the end of a small disk.
      final filler = await Process.start('bash', [
        ...['-c', r'ulimit -f 1024; exec bash -c "$@"', 'limited'],
        ...[fillScript, file.path, '60'],
      ]);
      while (!file.existsSync() || file.lengthSync() < 1 << 20) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      filler.kill();
      await filler.exitCode.timeout(const Duration(seconds: 10));
      expect(file.existsSync(), isFalse);
    },
    skip: onlyLinux,
  );

  test('a port on which somebody listens', () async {
    final other = await ServerSocket.bind('127.0.0.1', 0);
    expect(await takenPort([other.port]), other.port);
    await other.close();
    expect(await takenPort([other.port]), isNull);
  });

  test('a Redis that answers while ours has ended is not ours', () async {
    final programs = folder();
    for (final (name, does) in [
      ('valkey-server', r'echo $$ >"${0%/*}/pid"; exit 1'),
      // The other one answers once ours has ended, and not after a fixed time.
      (
        'valkey-cli',
        r'''
pid="${0%/*}/pid"
for i in $(seq 1000); do
  [ -s "$pid" ] && [ ! -d "/proc/$(cat "$pid")" ] && break
  sleep 0.01
done
echo PONG''',
      ),
    ]) {
      final file = File('${programs.path}/$name')
        ..writeAsStringSync('#!/bin/sh\n$does\n');
      Process.runSync('chmod', ['755', file.path]);
    }
    final stores = Stores(
      ['', programs.path, ''],
      folder().path,
      keepsFile: false,
    );
    await expectLater(stores.startRedis(), throwsStateError);
    await stores.stop();
  }, skip: onlyLinux);

  test('a service that is stopped while it starts ends', () async {
    final at = folder().path;
    final service = Service(
      'sleeper',
      ['sleep', '60'],
      folder: at,
      environment: const {},
      log: '$at/log',
    );
    final started = service.start();
    await service.stop('KILL').timeout(const Duration(seconds: 10));
    await started;
    expect(service.pid, isNull);
  }, skip: onlyLinux);

  group('what is asked after the last act', () {
    Attempt answer(int status, int took) =>
        Attempt(op: 'up', begin: 0, end: took, took: took, status: status);

    Future<List<String>> probed(Future<Attempt> Function() ask) async => [
      for (final finding in await probe([
        (name: '/up', status: 200, ask: ask),
      ], within: const Duration(milliseconds: 300)))
        finding.text,
    ];

    test('has the status of a route that is well', () async {
      expect(await probed(() async => answer(200, 10)), isEmpty);
      expect(
        await probed(() async => answer(404, 10)),
        List.filled(9, '/up: 404 null'),
      );
    });

    test('takes no longer than the limit, each time', () async {
      var n = 0;
      expect(await probed(() async => answer(200, ++n > 5 ? 900 : 10)), [
        '/up takes [10, 10, 10, 10, 10, 900, 900, 900, 900] ms',
      ]);
    });

    test('has an end, whatever does not answer', () async {
      expect(await probed(() => Completer<Attempt>().future), [
        '/up: no answer in time',
      ]);
    });
  });
}
