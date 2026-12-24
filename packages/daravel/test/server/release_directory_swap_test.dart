@TestOn('linux || mac-os')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/compiled_program.dart';
import '../support/temp_directory.dart';

/// The deploy of the deployment guide with real processes: releases beside
/// each other, `current` a link to one of them, the server started as
/// `current/bin/server` in `current`, and `SIGHUP` for a swap. Each process
/// tells the directory it runs in. The programs are compiled first: from
/// source each process compiles Daravel anew, and its start is not what is
/// tested.
void main() {
  late String child;
  late Directory root;
  late int port;
  late List<String> output;
  late Process server;

  Directory release(String name) => Directory(p.join(root.path, name));

  void make(String name) {
    final program = File(p.join(root.path, name, 'bin', 'server'))
      ..createSync(recursive: true)
      ..writeAsStringSync(
        '#!/bin/sh\n'
        "exec '${Platform.resolvedExecutable}' "
        "--packages='${p.absolute('..', '..', '.dart_tool', 'package_config.json')}' "
        "'$child'\n",
      );
    Process.runSync('chmod', ['+x', program.path]);
  }

  void point(String name) {
    final next = Link(p.join(root.path, 'next'))
      ..createSync(release(name).path);
    next.renameSync(p.join(root.path, 'current'));
  }

  Future<Map<String, Object?>> where(int at) async {
    final client = HttpClient();
    try {
      final request = await client.get('127.0.0.1', at, '/where');
      final response = await request.close();
      return jsonDecode(await utf8.decodeStream(response))
          as Map<String, Object?>;
    } finally {
      client.close(force: true);
    }
  }

  Future<void> says(String text, {int times = 1}) async {
    final watch = Stopwatch()..start();
    while (output.where((line) => line.contains(text)).length < times) {
      if (watch.elapsed > const Duration(minutes: 2)) {
        fail('no "$text" in:\n${output.join('\n')}');
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  /// Kills the process on [at] and waits for the one started in its place.
  Future<Map<String, Object?>> killed(int at) async {
    final before = (await where(at))['pid']! as int;
    Process.killPid(before, ProcessSignal.sigkill);
    final watch = Stopwatch()..start();
    while (true) {
      try {
        final now = await where(at);
        if (now['pid'] != before) {
          return now;
        }
      } on OSError {
        // No IOException: macOS says so of a connection that was reset.
      } on IOException {
        // Not back yet.
      }
      if (watch.elapsed > const Duration(minutes: 2)) {
        fail('process on $at is not back:\n${output.join('\n')}');
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }

  setUp(() async {
    final programs = Directory.systemTemp.createTempSync('daravel_programs');
    addTearDown(() => deleteTempDirectory(programs));
    final [supervisor, compiledChild] = await Future.wait([
      for (final name in ['release_supervisor.dart', 'child_server.dart'])
        compileProgram(p.join('test', 'server', 'fixtures', name), programs),
    ]);
    child = compiledChild;
    final temporary = Directory.systemTemp.createTempSync('daravel_release');
    addTearDown(() => deleteTempDirectory(temporary));
    root = Directory(temporary.resolveSymbolicLinksSync());
    output = [];
    make('release-1');
    make('release-2');
    point('release-1');
    // Below the ephemeral ranges: a client that dials a free port of those
    // can be connected to itself.
    port = 20000 + Random().nextInt(12000);
    server = await Process.start(Platform.resolvedExecutable, [
      '--packages=${p.absolute('..', '..', '.dart_tool', 'package_config.json')}',
      supervisor,
      '$port',
      p.join(root.path, 'current', 'bin', 'server'),
    ], workingDirectory: p.join(root.path, 'current'));
    for (final stream in [server.stdout, server.stderr]) {
      stream
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen(output.add);
    }
    addTearDown(() async {
      server.kill();
      await server.exitCode.timeout(
        const Duration(seconds: 30),
        onTimeout: () {
          server.kill(ProcessSignal.sigkill);
          return server.exitCode;
        },
      );
    });
    await says('processes listening on');
  });

  test(
    'a swap, and what is started again after it, runs in the new release, '
    'also when the release the server was started in is deleted',
    timeout: const Timeout(Duration(minutes: 10)),
    () async {
      expect((await where(port))['directory'], release('release-1').path);

      point('release-2');
      server.kill(ProcessSignal.sighup);
      await says('Swapped to generation 1');
      expect((await where(port + 2))['directory'], release('release-2').path);
      expect((await where(port + 3))['directory'], release('release-2').path);

      release('release-1').deleteSync(recursive: true);
      expect((await killed(port + 2))['directory'], release('release-2').path);

      make('release-3');
      point('release-3');
      server.kill(ProcessSignal.sighup);
      await says('Swapped to generation 2');
      expect((await where(port))['directory'], release('release-3').path);
    },
  );
}
