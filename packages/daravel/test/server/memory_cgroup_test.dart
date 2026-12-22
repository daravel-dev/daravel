@TestOn('linux')
@Timeout(Duration(minutes: 3))
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// A server in a container that is held to 256 MiB
/// (fixtures/memory_server.dart): what memory_restart_test.dart checks with
/// readings of its own, against a kernel that does kill. Needs Docker:
/// `DARAVEL_TEST_DOCKER=1 dart test test/server/memory_cgroup_test.dart`.
void main() {
  if (Platform.environment['DARAVEL_TEST_DOCKER'] != '1') {
    test('memory in a container', () {}, skip: 'needs DARAVEL_TEST_DOCKER=1');
    return;
  }
  late Directory directory;

  Future<String> run(String executable, List<String> arguments) async {
    final result = await Process.run(executable, arguments);
    expect(result.exitCode, 0, reason: '${result.stderr}');
    return '${result.stdout}'.trim();
  }

  /// Both streams: warnings go to the error output.
  Future<String> logs(String container) async {
    final result = await Process.run('docker', ['logs', container]);
    return '${result.stdout}\n${result.stderr}';
  }

  setUpAll(() async {
    directory = await Directory.systemTemp.createTemp('daravel_cgroup_');
    await run(Platform.resolvedExecutable, [
      'compile',
      'exe',
      p.join('test', 'server', 'fixtures', 'memory_server.dart'),
      '-o',
      p.join(directory.path, 'server'),
    ]);
  });
  tearDownAll(() => directory.delete(recursive: true));

  /// Starts the server; returns its container and how to ask it.
  Future<(String, Future<String> Function(String path))> serve(
    Map<String, String> environment,
  ) async {
    final container = await run('docker', [
      'run',
      '-d',
      ...['--memory', '256m', '--memory-swap', '256m', '--cpus', '2'],
      ...['-p', '127.0.0.1::8000'],
      for (final MapEntry(:key, :value) in environment.entries) ...[
        '-e',
        '$key=$value',
      ],
      ...['-v', '${directory.path}/server:/server:ro'],
      'debian:trixie-slim',
      ...['/server', '8000'],
    ]);
    addTearDown(() => run('docker', ['rm', '-f', container]));
    final port = int.parse(
      (await run('docker', ['port', container, '8000'])).split(':').last,
    );
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    Future<String> get(String path) async {
      final request = await client.get('127.0.0.1', port, path);
      return utf8.decodeStream(await request.close());
    }

    for (var i = 0; ; i++) {
      try {
        await get('/up');
        break;
      } on Exception {
        if (i == 100) {
          fail(await logs(container));
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
    // Past the time in which it does not restart.
    await Future<void>.delayed(const Duration(milliseconds: 3500));
    return (container, get);
  }

  /// Keeps 2 MiB more at a time until the server is gone: slowly enough that
  /// the last tenth of the limit takes longer than five readings.
  Future<void> leak(Future<String> Function(String path) get) async {
    try {
      while (true) {
        await get('/keep/2');
        await Future<void>.delayed(const Duration(milliseconds: 150));
      }
    } on Exception {
      return;
    }
  }

  Future<String> end(String container) async {
    await run('docker', ['wait', container]);
    return run('docker', [
      'inspect',
      '-f',
      '{{.State.ExitCode}} {{.State.OOMKilled}}',
      container,
    ]);
  }

  test('a leak ends in a drain and exit code 12, not in a kill; a full page '
      'cache does nothing', () async {
    final (container, get) = await serve({
      'APP_ISOLATES': '1',
      'SERVER_MEMORY_RESTART_PERCENT': '90',
    });
    expect(await get('/file/400'), '{"read":838860800}');
    await Future<void>.delayed(const Duration(seconds: 2));
    expect(await logs(container), isNot(contains('Memory:')));
    await leak(get);
    expect(await end(container), '12 false');
  });

  test('without the setting the kernel kills it, after a warning', () async {
    final (container, get) = await serve({'APP_ISOLATES': '1'});
    await leak(get);
    expect(await end(container), '137 true');
    expect(await logs(container), contains('Memory: '));
  });
}
