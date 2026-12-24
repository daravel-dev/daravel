// Each start of the program compiles it: more than the usual 30 s on a busy
// machine.
@Timeout(Duration(minutes: 3))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/compiled_program.dart';
import '../support/temp_directory.dart';

/// A child of `APP_PROCESSES` whose parent is gone ends, with 0, whatever its
/// stop meets: nobody else would end it (fixtures/parent_gone.dart).
void main() {
  late Directory directory;
  late String program;

  setUpAll(() async {
    directory = await Directory.systemTemp.createTemp('daravel_gone_');
    program = await compileProgram(
      p.join('test', 'server', 'fixtures', 'parent_gone.dart'),
      directory,
    );
  });
  tearDownAll(() => deleteTempDirectory(directory));

  for (final (does, said) in [
    ('works', 'stopped'),
    ('fails', 'the stop failed'),
    ('strays', 'the stop failed'),
  ]) {
    for (final guard in [false, true]) {
      test(
        'a stop that $does${guard ? ', in a zone with a guard' : ''}',
        () async {
          final child = await Process.start(Platform.resolvedExecutable, [
            program,
            does,
            if (guard) 'guarded',
          ]);
          addTearDown(() => child.kill(ProcessSignal.sigkill));
          final output = StringBuffer();
          final serving = Completer<void>();
          final read = Future.wait([
            for (final stream in [child.stdout, child.stderr])
              stream.transform(utf8.decoder).forEach((text) {
                output.write(text);
                if ('$output'.contains('serving') && !serving.isCompleted) {
                  serving.complete();
                }
              }),
          ]);
          await serving.future;
          // As the operating system does when the parent ends.
          await child.stdin.close();
          final code = await child.exitCode.timeout(
            const Duration(seconds: 30),
            onTimeout: () => fail('it still runs:\n$output'),
          );
          await read;
          expect(code, 0, reason: '$output');
          expect('$output', contains(said));
          expect('$output', isNot(contains('Unhandled exception')));
        },
      );
    }
  }
}
