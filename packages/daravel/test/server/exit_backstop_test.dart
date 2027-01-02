import 'dart:convert';
import 'dart:io';

import 'package:daravel/src/server/exit_backstop.dart';
import 'package:daravel/src/server/memory_watch.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// The end of a process whose server has stopped, and a program that goes on
/// (failed_start_test.dart has it with servers).
void main() {
  /// What a program does (fixtures/exit_backstop.dart): its exit code, and
  /// what it said.
  Future<(int, String)> program(String what) async {
    final result = await Process.run(Platform.resolvedExecutable, [
      p.join('test', 'server', 'fixtures', 'exit_backstop.dart'),
      what,
    ], stdoutEncoding: utf8);
    return (result.exitCode, '${result.stdout}'.trim());
  }

  test('ends the process once the report is written', () async {
    expect(await program('stay'), (7, 'reporting'));
  });

  for (final (what, report) in [
    ('takes a while', 'serve'),
    ('fails', 'serve-failing'),
  ]) {
    test('a program that serves again while the report $what goes '
        'on', () async {
      expect(await program(report), (0, 'reporting\nwent on'));
    });
  }

  test('keeps nothing of a stop that the program went on after', () async {
    final before = exitCode;
    addTearDown(() => exitCode = before);
    exitCode = 0;
    WeakReference<Object> arm(Duration limit) {
      final held = Object();
      ExitBackstop.arm(limit, 7, () async => '$held', ifFailed: true).ignore();
      return WeakReference(held);
    }

    final served = arm(const Duration(minutes: 1));
    await Future<void>.delayed(const Duration(milliseconds: 200));
    ExitBackstop.disarm();
    // Its time passes with an exit code of 0.
    final succeeded = arm(const Duration(milliseconds: 1));
    // Not read in the loop: its frame would keep them.
    bool isKept() => (served.target ?? succeeded.target) != null;
    final waited = Stopwatch()..start();
    while (isKept() && waited.elapsed < const Duration(seconds: 10)) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      collectGarbage();
    }
    expect(served.target, isNull, reason: 'it serves again');
    expect(succeeded.target, isNull, reason: 'it ends by itself');
  });
}
